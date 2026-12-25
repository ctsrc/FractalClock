//
//  FractalClockView.swift
//  FractalClock
//
//  Created by Rob Mayoff on 5/20/07.
//  Copyright (c) 2007, Rob Mayoff. Dedicated to the public domain.
//

import AppKit
import Foundation
import Darwin
import Metal
import MetalKit
import QuartzCore
import ScreenSaver
import simd

// MARK: - Tuning constants

/// Far too big for any mortal computer.
private let maxAlphaDepth = 32
private let framesPerSecond: TimeInterval = 24
private let colorAdjustment: Float = 0.85
/// In points, as the old glLineWidth(2.) call specified.
private let lineWidth: Float = 2.0
/// Bounds the per-frame vertex buffer for absurdly large displays.
private let maxAllocatedDepth = 16

// MARK: - Frame statistics

// We use these variables to track CPU usage and tune the recursion depth
// accordingly.
private var accumulatedSeconds: TimeInterval = 0
private var accumulatedFrames: Double = 0
private var framesBetweenDepthChanges: Double = 0
private var targetDepth = 0
private var viewsCount = 0
private var totalPixelCount: Double = 0

// Diagnostics: a heartbeat on the first frames and every 48th, plus a
// one-time log for each way drawing can be skipped.
private var frameNumber: UInt = 0
private var loggedNoPipeline = false
private var loggedBadBounds = false
private var loggedNoDrawable = false
private var loggedNoMsaa = false

/// The alpha of each branch: the root is opaque, deeper branches fade as
/// 1/depth.
private let alphaForDepth: [Float] = {
    var alphas = [Float](repeating: 0, count: maxAlphaDepth)
    alphas[0] = 1
    for depth in 1..<maxAlphaDepth {
        alphas[depth] = Float(pow(Double(depth), -1.0))
    }
    return alphas
}()

// MARK: - Geometry

// Swift 3 and Swift 4 expose the SIMD vectors as float2/float4.  Swift 5
// also provides the generic SIMD2/SIMD4 names.  Keep the aliases in one
// place so the same vertex layout is used by every supported compiler.
#if swift(>=5.0)
private typealias FCFloat2 = SIMD2<Float>
private typealias FCFloat4 = SIMD4<Float>
#else
private typealias FCFloat2 = float2
private typealias FCFloat4 = float4
#endif

/// One vertex of a line-segment triangle.  The layout must match the
/// FCVertex struct in FractalClockShaders.metal: float4 aligns color to
/// 16 bytes, so color starts at offset 16 and the struct is 32 bytes.
private struct FCVertex {
    var position: FCFloat2 // clip space, -1..1
    var color: FCFloat4
}

/// Mutable state for one frame's drawBranch recursion.
private struct DrawContext {
    var vertices: UnsafeMutablePointer<FCVertex>
    var count: Int
    var capacity: Int
    var halfWidth: Float // line half-width in points
    var scaleX: Float    // points -> clip space
    var scaleY: Float
}

/// The top half of a rotation matrix for a rotation of `rotation`
/// (1 = a full revolution), scaled by `scale`: (cos * scale, sin * scale).
private typealias Rotator = FCFloat2

private func makeRotator(_ rotation: Double, _ scale: Double) -> Rotator {
    let radians = 2 * Double.pi * rotation
    return Rotator(Float(cos(radians) * scale), Float(sin(radians) * scale))
}

/** Apply `rotator` to the vector described by `size`, returning a new size. */

private func rotate(_ rotator: Rotator, _ size: NSSize) -> NSSize {
    // Each component is computed on its own, with explicit types.  Writing
    // both components as one NSSize(...) expression makes the Swift type
    // checker give up on some compilers (the x86_64 build fails with
    // "unable to type-check this expression in reasonable time").
    let width: Double = Double(size.width)
    let height: Double = Double(size.height)
    let cosine: Double = Double(rotator[0])
    let sine: Double = Double(rotator[1])
    let x: Double = width * cosine
    let y: Double = height * sine
    let newWidth: Double = x - y
    let u: Double = width * sine
    let v: Double = height * cosine
    let newHeight: Double = u + v
    return NSSize(width: newWidth, height: newHeight)
}

// MARK: - Clock mode inference

/// The host (legacyScreenSaver on modern macOS) cannot always be trusted to
/// report the correct isPreview flag, so the saver infers a clock mode from
/// the view geometry instead.
private enum ClockMode {
    case unknown
    case preview
    case fullScreen
}

/// Return whether the host is running Catalina or a later version of macOS.
private func isCatalinaOrLater() -> Bool {
    let version = ProcessInfo.processInfo.operatingSystemVersion
    return version.majorVersion > 10
        || (version.majorVersion == 10 && version.minorVersion >= 15)
}

private func sizeIsEqual(_ first: NSSize, _ second: NSSize) -> Bool {
    return abs(first.width - second.width) < 1.0
        && abs(first.height - second.height) < 1.0
}

/// Infer a clock mode from geometry because legacyScreenSaver can report the
/// wrong isPreview value.
private func inferClockMode(for frame: NSRect) -> ClockMode {
    // An empty frame is ambiguous.  Unknown mode uses normal local time rather
    // than accidentally enabling the preview speed-up.
    if frame.size.width <= 0 || frame.size.height <= 0 {
        return .unknown
    }

    // Do not mistake a screen-sized view for a thumbnail.  The visible frame
    // is included because some hosts use it instead of the full screen frame.
    // Swift 3 imports +screens as an optional method; Swift 4 makes it a
    // non-optional property.
    #if swift(>=4.0)
    let screens: [NSScreen] = NSScreen.screens
    #else
    let screens: [NSScreen] = NSScreen.screens() ?? []
    #endif
    for screen in screens {
        if sizeIsEqual(frame.size, screen.frame.size)
            || sizeIsEqual(frame.size, screen.visibleFrame.size) {
            return .fullScreen
        }
    }

    // Only classify unambiguously small frames as previews.  Other sizes stay
    // unknown so that a later resize can resolve them.
    if frame.size.width < 400 && frame.size.height < 300 {
        return .preview
    }
    if frame.size.width >= 500 && frame.size.height >= 500 {
        return .fullScreen
    }

    return .unknown
}

/// Return the number of seconds since midnight, local time.  If `isPreview`,
/// speed time up for more action in the preview window.
private func getNow(_ isPreview: Bool) -> TimeInterval {
    let date = Date()
    var now = date.timeIntervalSince1970
    let components = Calendar.current.dateComponents(
        [.hour, .minute, .second], from: date)
    // Keep each optional component and each arithmetic step separate.  Some
    // compilers have difficulty type-checking the combined expression.
    let hourComponent: Int = components.hour ?? 0
    let minuteComponent: Int = components.minute ?? 0
    let secondComponent: Int = components.second ?? 0
    let hourSeconds: Int = hourComponent * 60 * 60
    let minuteSeconds: Int = minuteComponent * 60
    let hourAndMinuteSeconds: Int = hourSeconds + minuteSeconds
    let secondsSinceMidnight: Int = hourAndMinuteSeconds + secondComponent
    now = Double(secondsSinceMidnight) + now.truncatingRemainder(dividingBy: 1)
    if isPreview {
        now = (now * 6).truncatingRemainder(dividingBy: 60 * 60 * 24)
    }
    return now
}

/// Return the rotation amount (between 0 and 1) that a hand would have at
/// time `now` if it makes one rotation every `period` seconds.  A rotation of
/// 0 (or 1) is along the positive X axis.  A rotation of 1/4 is along the
/// positive Y axis.
private func getRotation(_ now: TimeInterval, _ period: TimeInterval) -> Double {
    return 0.25 - now.truncatingRemainder(dividingBy: period) / period
}

/// Interpolate between the levels of `phases` as time `now` advances: hold
/// each level for its duration, then ease to the next level (or back to the
/// first) over `transitionSeconds` along a cosine curve.
private func transition(_ now: TimeInterval, transitionSeconds: TimeInterval,
                        phases: [(TimeInterval, Double)]) -> Double {
    precondition(!phases.isEmpty)

    let totalSeconds = phases.reduce(0.0) { partial, phase in
        return partial + phase.1 + transitionSeconds
    }
    var modnow = now.truncatingRemainder(dividingBy: totalSeconds)
    let level0 = phases[0].1

    for (index, phase) in phases.enumerated() {
        let (seconds, startLevel) = phase

        if modnow < seconds {
            return startLevel
        }

        modnow -= seconds
        if modnow <= transitionSeconds {
            let endLevel = index + 1 < phases.count ? phases[index + 1].1 : level0
            return endLevel + (startLevel - endLevel) *
                (cos(Double.pi * modnow / transitionSeconds) + 1) * 0.5
        }

        modnow -= transitionSeconds
    }

    // Unreachable: the walk always lands inside a transition window.
    return level0
}

private func getRootAndRotators(_ isPreview: Bool, _ bounds: NSRect)
    -> (root: NSRect, r0: Rotator, r1: Rotator)
{
    let now = getNow(isPreview)
    let hourRotation = getRotation(now, 12 * 60 * 60)
    let minuteRotation = getRotation(now, 60 * 60)
    let secondRotation = getRotation(now, 60)

    let scale = transition(now, transitionSeconds: 12, phases: [
        (61, 1),
        (61, 0.793700525984099737375852819636), // cube root of 1/2
    ])

    let r0 = makeRotator(secondRotation - hourRotation, -scale)
    let r1 = makeRotator(minuteRotation - hourRotation, -scale)

    let r = makeRotator(hourRotation, 1)
    let rootSize = min(bounds.size.width, bounds.size.height) / 6
    let size = rotate(r, NSSize(width: -rootSize, height: 0))
    let root = NSRect(
        x: bounds.midX - size.width,
        y: bounds.midY - size.height,
        width: size.width,
        height: size.height)
    return (root, r0, r1)
}

// MARK: - Drawing the fractal

/// The root branch starts out white.
private let rootColor: (Float, Float, Float) = (1, 1, 1)

/** Append one line segment as two triangles (6 vertices).  Each triangle
 carries one color and one alpha, exactly as the old glColor4f + GL_LINES
 pair emitted per segment; the pipeline blends them with
 GL_SRC_ALPHA/ONE_MINUS_SRC_ALPHA semantics. */

private func emitSegment(_ ctx: inout DrawContext, x1: Float, y1: Float,
                         x2: Float, y2: Float, color: (Float, Float, Float),
                         alpha: Float)
{
    guard ctx.count + 6 <= ctx.capacity else { return }

    let dx = x2 - x1
    let dy = y2 - y1
    let length = sqrtf(dx * dx + dy * dy)
    guard length >= 1e-6 else { return }

    // Perpendicular offset for the 2-point-wide line.
    let nx = -dy / length * ctx.halfWidth
    let ny = dx / length * ctx.halfWidth

    let (r, g, b) = color

    // Corners A = p1+n, B = p1-n, C = p2+n, D = p2-n;
    // triangles (A,B,C) and (C,B,D).
    let ax: Float = x1 + nx
    let bx: Float = x1 - nx
    let cx: Float = x2 + nx
    let dx2: Float = x2 - nx
    let ay: Float = y1 + ny
    let by: Float = y1 - ny
    let cy: Float = y2 + ny
    let dy2: Float = y2 - ny
    let px: [Float] = [ax, bx, cx, cx, bx, dx2]
    let py: [Float] = [ay, by, cy, cy, by, dy2]

    for i in 0..<6 {
        let vertex = ctx.vertices + ctx.count
        ctx.count += 1
        vertex.pointee.position = FCFloat2(px[i] * ctx.scaleX - 1, py[i] * ctx.scaleY - 1)
        vertex.pointee.color = FCFloat4(r, g, b, alpha)
    }
}

private func drawBranch(_ line: NSRect, r0: Rotator, r1: Rotator, depth: Int,
                        depthLeft: Int, color: (Float, Float, Float),
                        ctx: inout DrawContext)
{
    let p2 = NSPoint(x: line.origin.x + line.size.width,
                     y: line.origin.y + line.size.height)

    if depthLeft >= 1 {
        var newLine = NSRect(origin: p2, size: .zero)
        var newColor = (color.0, 0.92 * color.1, color.2)

        newLine.size = rotate(r0, line.size)
        newColor.0 = colorAdjustment * color.0
        newColor.2 = 0.1 + colorAdjustment * color.2
        drawBranch(newLine, r0: r0, r1: r1, depth: depth + 1,
                   depthLeft: depthLeft - 1, color: newColor, ctx: &ctx)

        newLine.size = rotate(r1, line.size)
        newColor.0 = 0.1 + colorAdjustment * color.0
        newColor.2 = colorAdjustment * color.2
        drawBranch(newLine, r0: r0, r1: r1, depth: depth + 1,
                   depthLeft: depthLeft - 1, color: newColor, ctx: &ctx)
    }

    if depth == 0 {
        // The root branch starts at the center of the bounds, not its corner.
        emitSegment(&ctx,
            x1: Float(line.origin.x + line.size.width * 0.5),
            y1: Float(line.origin.y + line.size.height * 0.5),
            x2: Float(p2.x), y2: Float(p2.y),
            color: color, alpha: alphaForDepth[depth])
    } else {
        emitSegment(&ctx,
            x1: Float(line.origin.x), y1: Float(line.origin.y),
            x2: Float(p2.x), y2: Float(p2.y),
            color: color, alpha: alphaForDepth[depth])
    }
}

// MARK: - FractalClockView

/** FractalClock is a ScreenSaver that displays a clock whose hands are the
 root of a fractal.  Each frame is rendered with Metal: an MTKView subview
 hosts the drawing, fed by FractalClockShaders.metal. */

@objc(FractalClockView)
final class FractalClockView: ScreenSaverView, MTKViewDelegate {

    private var mtkView: MTKView?
    private var device: MTLDevice?
    private var commandQueue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private var vertexBuffer: MTLBuffer?
    private var msaaTexture: MTLTexture? // cached at drawable size for the 4x resolve
    private var clockMode: ClockMode = .unknown
    private var clockCanInferMode = false

    override init?(frame frameRect: NSRect, isPreview: Bool) {
        let useGeometry = isCatalinaOrLater()
        var mode: ClockMode
        if !useGeometry {
            mode = isPreview ? .preview : .fullScreen
        } else {
            mode = inferClockMode(for: frameRect)
            // A host-provided NO is useful evidence for an otherwise ambiguous
            // frame.  The incorrect YES values are the ones being worked around.
            if mode == .unknown && !isPreview {
                mode = .fullScreen
            }
        }

        // Pass the corrected value to the superclass as well as using it below.
        super.init(frame: frameRect, isPreview: mode == .preview)

        clockMode = mode
        clockCanInferMode = useGeometry && mode == .unknown
        updateClockMode(for: frame)
        animationTimeInterval = 1.0 / framesPerSecond
    }

    private func updateClockMode(for frame: NSRect) {
        guard clockCanInferMode, clockMode == .unknown else { return }

        let mode = inferClockMode(for: frame)
        if mode == .unknown {
            return
        }

        // Keep the mode for the lifetime of this view.  In particular, a later
        // full-screen resize must not turn a normal-time clock into a 6x preview.
        clockMode = mode
        clockCanInferMode = false
    }

    // `setFrame:` is the setter of NSView's `frame` property in the imported
    // interface, so the override goes on the property rather than a method.
    override var frame: NSRect {
        get { return super.frame }
        set {
            super.frame = newValue
            updateClockMode(for: newValue)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateClockMode(for: frame)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    deinit {
        mtkView?.delegate = nil
    }

    private func buildRenderPipeline(for view: MTKView) -> Bool {
        guard let device = device else { return false }

        // A screen saver runs inside a host application, so Bundle.main is
        // the host's bundle.  This saver's own bundle holds the shader.
        let bundle = Bundle(for: type(of: self))

        // Xcode builds compile FractalClockShaders.metal into default.metallib.
        var library: MTLLibrary?
        if let libraryPath = bundle.path(forResource: "default", ofType: "metallib") {
            do {
                library = try device.makeLibrary(filepath: libraryPath)
            } catch {
                NSLog("FractalClock: could not load \(libraryPath): \(error)")
            }
        }

        if library == nil {
            // Builds with only the Xcode Command Line Tools ship the shader as
            // source instead -- the metal compiler does not come with the
            // Command Line Tools -- so compile it here, once, on first use.
            guard let shaderPath = bundle.path(forResource: "FractalClockShaders",
                                               ofType: "metal") else {
                NSLog("FractalClock: neither default.metallib nor FractalClockShaders.metal is in \(bundle.bundlePath)")
                return false
            }

            let source: String
            do {
                source = try String(contentsOfFile: shaderPath, encoding: .utf8)
            } catch {
                NSLog("FractalClock: could not read \(shaderPath): \(error)")
                return false
            }

            do {
                library = try device.makeLibrary(source: source, options: nil)
            } catch {
                NSLog("FractalClock: could not compile FractalClockShaders.metal: \(error)")
                return false
            }
        }

        guard let vertexFunction = library?.makeFunction(name: "fc_vertex"),
              let fragmentFunction = library?.makeFunction(name: "fc_fragment") else {
            NSLog("FractalClock: the shader must define fc_vertex and fc_fragment")
            return false
        }

        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = "FractalClock"
        descriptor.vertexFunction = vertexFunction
        descriptor.fragmentFunction = fragmentFunction
        descriptor.colorAttachments[0].pixelFormat = view.colorPixelFormat
        descriptor.sampleCount = view.sampleCount
        // Same blending as the old glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA).
        descriptor.colorAttachments[0].isBlendingEnabled = true
        descriptor.colorAttachments[0].rgbBlendOperation = .add
        descriptor.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        descriptor.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        descriptor.colorAttachments[0].alphaBlendOperation = .add
        descriptor.colorAttachments[0].sourceAlphaBlendFactor = .sourceAlpha
        descriptor.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha

        do {
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            NSLog("FractalClock: could not create the render pipeline: \(error)")
            return false
        }
        return true
    }

    override func startAnimation() {
        super.startAnimation()

        viewsCount += 1
        totalPixelCount += Double(bounds.size.width * bounds.size.height)

        targetDepth = 4
        framesBetweenDepthChanges = framesPerSecond
        accumulatedFrames = 0
        accumulatedSeconds = 0

        if mtkView != nil {
            return
        }

        guard let device = MTLCreateSystemDefaultDevice() else {
            NSLog("FractalClock: this machine has no Metal device; the saver will show nothing.")
            return
        }
        self.device = device
        commandQueue = device.makeCommandQueue()

        // Avoid shadowing the mtkView property in Swift 3.
        let metalView = MTKView(frame: bounds, device: device)
        self.mtkView = metalView
        #if swift(>=4.0)
        metalView.autoresizingMask = [.width, .height]
        #else
        metalView.autoresizingMask = [.viewWidthSizable, .viewHeightSizable]
        #endif
        metalView.colorPixelFormat = .bgra8Unorm
        metalView.sampleCount = 4 // match the old GL_LINE_SMOOTH antialiasing
        metalView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        // animateOneFrame draws synchronously; MTKView must not draw on its own.
        metalView.isPaused = true
        metalView.delegate = self
        addSubview(metalView)

        if !buildRenderPipeline(for: metalView) {
            NSLog("FractalClock: fractal rendering is disabled until this is fixed.")
        }
    }

    override func stopAnimation() {
        super.stopAnimation()
        viewsCount -= 1
        if viewsCount == 0 {
            totalPixelCount = 0
        } else {
            totalPixelCount -= Double(bounds.size.width * bounds.size.height)
        }
    }

    override var isOpaque: Bool {
        return true
    }

    func draw(in view: MTKView) {
        precondition(MemoryLayout<FCVertex>.size == 32
            && MemoryLayout<FCVertex>.stride == 32,
            "FCVertex layout changed; FractalClockShaders.metal must match")

        frameNumber += 1
        if frameNumber <= 5 || frameNumber % 48 == 0 {
            NSLog("FractalClock: frame \(frameNumber) start")
        }

        guard let pipeline = pipeline, let commandQueue = commandQueue else {
            // startAnimation hasn't built the pipeline (or there is no Metal device).
            if !loggedNoPipeline {
                loggedNoPipeline = true
                NSLog("FractalClock: not drawing (pipeline=\(String(describing: self.pipeline)) commandQueue=\(String(describing: self.commandQueue)))")
            }
            return
        }

        let bounds = self.bounds
        if bounds.size.width < 1 || bounds.size.height < 1 {
            if !loggedBadBounds {
                loggedBadBounds = true
                NSLog("FractalClock: not drawing (saver bounds \(bounds.size.width) x \(bounds.size.height))")
            }
            return
        }

        // Manage the CAMetalLayer drawable directly.  MTKView's
        // currentDrawable/currentRenderPassDescriptor belong to the view's own
        // display cycle, which never runs while the view is paused and drawing is
        // driven synchronously from animateOneFrame -- going through them again
        // after the first frame is what left the saver frozen on frame one.
        guard let layer = view.layer as? CAMetalLayer else { return }
        var scale = layer.contentsScale
        if scale <= 0 {
            scale = 1.0
        }
        let drawableSize = CGSize(width: bounds.size.width * scale,
                                  height: bounds.size.height * scale)
        if layer.drawableSize != drawableSize {
            layer.drawableSize = drawableSize
        }

        let drawableWidth = Int(drawableSize.width)
        let drawableHeight = Int(drawableSize.height)
        if msaaTexture == nil
            || msaaTexture!.width != drawableWidth
            || msaaTexture!.height != drawableHeight {
            msaaTexture = nil
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: view.colorPixelFormat,
                width: drawableWidth,
                height: drawableHeight,
                mipmapped: false)
            desc.textureType = .type2DMultisample
            desc.sampleCount = view.sampleCount
            desc.usage = .renderTarget
            desc.storageMode = .private
            msaaTexture = device?.makeTexture(descriptor: desc)
            if msaaTexture == nil {
                if !loggedNoMsaa {
                    loggedNoMsaa = true
                    NSLog("FractalClock: could not create \(drawableWidth)x\(drawableHeight) MSAA texture")
                }
                return
            }
        }

        guard let drawable = layer.nextDrawable() else {
            if !loggedNoDrawable {
                loggedNoDrawable = true
                NSLog("FractalClock: not drawing (no drawable; layer \(layer.drawableSize.width) x \(layer.drawableSize.height))")
            }
            return
        }

        let renderPass = MTLRenderPassDescriptor()
        renderPass.colorAttachments[0].texture = msaaTexture
        renderPass.colorAttachments[0].loadAction = .clear
        renderPass.colorAttachments[0].storeAction = .multisampleResolve
        renderPass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        renderPass.colorAttachments[0].resolveTexture = drawable.texture

        let startTime = Date.timeIntervalSinceReferenceDate

        let (root, r0, r1) = getRootAndRotators(clockMode == .preview, bounds)

        // The recursion walks branches in pairs, so the tree has 2^(depth+1)-1
        // segments and each segment needs 6 vertices.
        let capDepth = min(targetDepth, maxAllocatedDepth)
        let maxVertices = ((1 << (capDepth + 1)) - 1) * 6
        let needed = maxVertices * MemoryLayout<FCVertex>.stride
        if vertexBuffer == nil || vertexBuffer!.length < needed {
            vertexBuffer = device?.makeBuffer(length: needed, options: .storageModeManaged)
        }
        guard let vertexBuffer = vertexBuffer else { return }

        let capacity = vertexBuffer.length / MemoryLayout<FCVertex>.stride
        var ctx = DrawContext(
            vertices: vertexBuffer.contents().bindMemory(to: FCVertex.self,
                                                         capacity: capacity),
            count: 0,
            capacity: capacity,
            halfWidth: lineWidth * 0.5,
            scaleX: 2 / Float(bounds.size.width),
            scaleY: 2 / Float(bounds.size.height))

        drawBranch(root, r0: r0, r1: r1, depth: 0, depthLeft: targetDepth,
                   color: rootColor, ctx: &ctx)

        if ctx.count > 0 {
            #if swift(>=4.0)
            // Swift 4 added the Range<Int> convenience overload.
            vertexBuffer.didModifyRange(0..<(ctx.count * MemoryLayout<FCVertex>.stride))
            #else
            // Swift 3 imports the Objective-C NSRange method directly.
            vertexBuffer.didModifyRange(NSMakeRange(0, ctx.count * MemoryLayout<FCVertex>.stride))
            #endif
        }

        #if swift(>=4.0)
        guard let commandBuffer = commandQueue.makeCommandBuffer() else {
            return
        }
        #else
        // Swift 3 imports this method as returning a non-optional buffer.
        let commandBuffer = commandQueue.makeCommandBuffer()
        #endif
        #if swift(>=4.0)
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPass) else {
            return
        }
        #else
        // Swift 3 imports this method as returning a non-optional encoder.
        let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPass)
        #endif
        encoder.setRenderPipelineState(pipeline)
        #if swift(>=4.0)
        encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
        #else
        encoder.setVertexBuffer(vertexBuffer, offset: 0, at: 0)
        #endif
        if ctx.count > 0 {
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: ctx.count)
        }
        encoder.endEncoding()
        // Without presentDrawable: the rendered texture never reaches the screen
        // and the saver stays black no matter what was drawn.
        commandBuffer.present(drawable)
        commandBuffer.commit()
        // The old renderer called glFinish() and timed the frame the same way.
        commandBuffer.waitUntilCompleted()

        if frameNumber <= 5 || frameNumber % 48 == 0 {
            NSLog("FractalClock: frame \(frameNumber) done (\(ctx.count) vertices)")
        }

        let endTime = Date.timeIntervalSinceReferenceDate

        accumulatedSeconds += endTime - startTime
        accumulatedFrames += 1
        if accumulatedFrames >= framesBetweenDepthChanges * Double(viewsCount) {
            let fps = accumulatedFrames / (Double(viewsCount) * accumulatedSeconds)
            accumulatedFrames = 0
            accumulatedSeconds = 0

            if fps > 2.5 * framesPerSecond {
                targetDepth += 1
            } else if fps < 1.5 * framesPerSecond {
                targetDepth = max(0, targetDepth - 1)
            }

            if totalPixelCount > 0 {
                let maxDepth = Int(ceil(log2(sqrt(totalPixelCount))))
                if targetDepth > maxDepth {
                    targetDepth = max(0, maxDepth)
                }
            }
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        // Nothing to do: the vertex buffer maps points to clip space per frame.
    }

    override func animateOneFrame() {
        guard let mtkView = mtkView else { return }
        // startAnimation can run before the saver view has been laid out, so keep
        // the Metal view matched to the saver view's bounds.
        let bounds = self.bounds
        if mtkView.frame != bounds {
            mtkView.frame = bounds
        }
        // The screen saver's timer is the frame clock: draw synchronously instead
        // of relying on -[MTKView setNeedsDisplay] plumbing.
        draw(in: mtkView)
    }

    // The 10.12 SDK declares these as methods; newer SDKs declare them as
    // properties.  Keep the overrides explicit in both importer forms.
    #if swift(>=4.0)
    override var hasConfigureSheet: Bool {
        return false
    }

    override var configureSheet: NSWindow? {
        return nil
    }
    #else
    override func hasConfigureSheet() -> Bool {
        return false
    }

    override func configureSheet() -> NSWindow? {
        return nil
    }
    #endif
}
