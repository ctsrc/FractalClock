//
//  FractalClockView.m
//  FractalClock
//
//  Created by Rob Mayoff on 5/20/07.
//  Copyright (c) 2007, Rob Mayoff. Dedicated to the public domain.
//

#import "FractalClockView.h"
// MetalKit does not pull in every Metal header (MTLBuffer, for one, is not
// declared transitively), so import the Metal umbrella explicitly.
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
// CAMetalDrawable (MTKView's currentDrawable) lives in QuartzCore.
#import <QuartzCore/CAMetalLayer.h>
#import <simd/simd.h>
#import <math.h>
#import <time.h>
#import <stdarg.h>

#define MaxDepth 32 // Far too big for any mortal computer
#define FramesPerSecond 24.
#define ColorAdjustment 0.85
#define LineWidth 2.0 // in points, as the old glLineWidth(2.) call specified

// Bounds the per-frame vertex buffer for absurdly large displays.
#define MaxAllocatedDepth 16

// I use these variables to track CPU usage and tune the recursion depth accordingly.
static NSTimeInterval accumulatedSeconds;
static double accumulatedFrames;
static double framesBetweenDepthChanges;
static unsigned int targetDepth;
static unsigned int viewsCount;
static double totalPixelCount;

typedef float Rotator[2];
float alphaForDepth[MaxDepth];

// One vertex of a line-segment triangle.  The layout must match the
// FCVertex struct in FractalClockShaders.metal: float4 aligns color to 16
// bytes, so the struct is 32 bytes.
typedef struct {
    vector_float2 position; // clip space, -1..1
    vector_float4 color;
} FCVertex;

_Static_assert(sizeof(vector_float2) == 8, "FCVertex layout changed");
_Static_assert(sizeof(FCVertex) == 32, "FCVertex layout changed");

// Mutable state for one frame's drawBranch recursion.
typedef struct {
    FCVertex *vertices;
    NSUInteger count;
    NSUInteger capacity;
    float halfWidth; // line half-width in points
    float scaleX;    // points -> clip space
    float scaleY;
} FCDrawContext;

static double
transition(double now, double transitionSeconds, ...)
{
    va_list ap;
    
    double totalSeconds = 0;
    va_start(ap, transitionSeconds);
    while (1) {
        double seconds = va_arg(ap, double);
        if (seconds == 0)
            break;
        totalSeconds += seconds + transitionSeconds;
        va_arg(ap, double);
    }
    va_end(ap);
    
    double modnow = fmod(now, totalSeconds);
    double level0;
    va_start(ap, transitionSeconds);
    va_arg(ap, double);
    level0 = va_arg(ap, double);
    va_end(ap);

    double startLevel, endLevel;
    va_start(ap, transitionSeconds);
    while (1) {
        double seconds = va_arg(ap, double);
        startLevel = va_arg(ap, double);
        
        if (modnow < seconds) {
            endLevel = startLevel;
            break;
        }
        
        modnow -= seconds;
        if (modnow <= transitionSeconds) {
            seconds = va_arg(ap, double);
            endLevel = (seconds == 0) ? level0 : va_arg(ap, double);
            break;
        }
        
        modnow -= transitionSeconds;
    }
    va_end(ap);
    
    if (startLevel == endLevel)
        return startLevel;
    
    else {
        return endLevel + (startLevel - endLevel) *
            (cos(M_PI*modnow/transitionSeconds) + 1) * .5;
    }
}

/** Set `rotator' to the top half of the rotation matrix for a rotation of `rotation' (1 = a full revolution), scaled by `scale'. */

static void
initRotator(Rotator rotator, double rotation, double scale)
{
    double radians = 2 * M_PI * rotation;
    rotator[0] = cos(radians) * scale;
    rotator[1] = sin(radians) * scale;
}

/** Apply `rotator' to the vector described by `s0', returning a new vector. */

static NSSize
rotateSize(Rotator rotator, NSSize s0)
{
    return NSMakeSize(
        s0.width * rotator[0] - s0.height * rotator[1],
        s0.width * rotator[1] + s0.height * rotator[0]);
}

/** Return whether the host is running Catalina or a later version of macOS.
    Older hosts (El Capitan through Mojave) get the legacy isPreview flag. */

static BOOL
FCIsCatalinaOrLater(void)
{
    NSOperatingSystemVersion version = [[NSProcessInfo processInfo] operatingSystemVersion];
    return version.majorVersion > 10 ||
        (version.majorVersion == 10 && version.minorVersion >= 15);
}

static BOOL
FCSizeIsEqual(NSSize first, NSSize second)
{
    return fabs(first.width - second.width) < 1.0 &&
        fabs(first.height - second.height) < 1.0;
}

/** Infer a clock mode from geometry because legacyScreenSaver can report the wrong isPreview value. */

static FCClockMode
FCClockModeForFrame(NSRect frame)
{
    // An empty frame is ambiguous.  Unknown mode uses normal local time rather
    // than accidentally enabling the preview speed-up.
    if (frame.size.width <= 0. || frame.size.height <= 0.)
        return FCClockModeUnknown;

    // Do not mistake a screen-sized view for a thumbnail.  The visible frame
    // is included because some hosts use it instead of the full screen frame.
    for (NSScreen *screen in [NSScreen screens]) {
        if (FCSizeIsEqual(frame.size, [screen frame].size) ||
            FCSizeIsEqual(frame.size, [screen visibleFrame].size))
            return FCClockModeFullScreen;
    }

    // Only classify unambiguously small frames as previews.  Other sizes stay
    // unknown so that a later resize can resolve them.
    if (frame.size.width < 400. && frame.size.height < 300.)
        return FCClockModePreview;
    if (frame.size.width >= 500. && frame.size.height >= 500.)
        return FCClockModeFullScreen;

    return FCClockModeUnknown;
}

/** Return the number of seconds since midnight, local time.  If isPreview is YES, speed time up for more action in the preview window. */

static double
getNow(BOOL isPreview)
{
    double now = [NSDate timeIntervalSinceReferenceDate] + NSTimeIntervalSince1970;
    struct tm tms;
    time_t tt = (time_t)now;
    localtime_r(&tt, &tms);
    now = ((tms.tm_hour * 60) + tms.tm_min) * 60 + tms.tm_sec + fmod(now, 1.);
    if (isPreview)
        now = fmod(now * 6, 60 * 60 * 24);
    return now;
}

/** Return the rotation amount (between 0 and 1) that a hand would have at time `now' if it makes one rotation every `period' seconds. A rotation of 0 (or 1) is along the positive X axis.  A rotation of 1/4 is along the positive Y axis. */

static double
getRotation(double now, double period)
{
    return .25 - fmod(now, period) / period;
}

static NSRect
getRootAndRotators(BOOL isPreview, NSRect bounds, Rotator r0, Rotator r1)
{
    double now = getNow(isPreview);
    double hourRotation = getRotation(now, 12 * 60 * 60);
    double minuteRotation = getRotation(now, 60 * 60);
    double secondRotation = getRotation(now, 60);
    
    double scale = transition(now, 12.,
        61., 1.,
        61., 0.793700525984099737375852819636, // cube root of 1/2
        0.);
        
    initRotator(r0, secondRotation - hourRotation, -scale);
    initRotator(r1, minuteRotation - hourRotation, -scale);

    Rotator r;
    initRotator(r, hourRotation, 1);
    double rootSize = MIN(bounds.size.width, bounds.size.height) / 6.;
    NSRect root;
    root.size = rotateSize(r, NSMakeSize(-rootSize, 0));
    root.origin.x = NSMidX(bounds) - root.size.width;
    root.origin.y = NSMidY(bounds) - root.size.height;
    return root;
}

/** Append one line segment as two triangles (6 vertices).  Each triangle carries one color and one alpha, exactly as the old glColor4f + GL_LINES pair emitted per segment; the pipeline blends them with GL_SRC_ALPHA/ONE_MINUS_SRC_ALPHA semantics. */

static void
emitSegment(FCDrawContext *ctx, float x1, float y1, float x2, float y2, const float *color, float alpha)
{
    if (ctx->count + 6 > ctx->capacity)
        return;

    float dx = x2 - x1;
    float dy = y2 - y1;
    float length = sqrtf(dx * dx + dy * dy);
    if (length < 1e-6)
        return;

    // Perpendicular offset for the 2-point-wide line.
    float nx = -dy / length * ctx->halfWidth;
    float ny = dx / length * ctx->halfWidth;

    float r = color[0], g = color[1], b = color[2];

    // Corners A = p1+n, B = p1-n, C = p2+n, D = p2-n;
    // triangles (A,B,C) and (C,B,D).
    float px[6] = { x1+nx, x1-nx, x2+nx, x2+nx, x1-nx, x2-nx };
    float py[6] = { y1+ny, y1-ny, y2+ny, y2+ny, y1-ny, y2-ny };

    for (int i = 0; i < 6; ++i) {
        FCVertex *v = &ctx->vertices[ctx->count++];
        v->position.x = px[i] * ctx->scaleX - 1.f;
        v->position.y = py[i] * ctx->scaleY - 1.f;
        v->color[0] = r;
        v->color[1] = g;
        v->color[2] = b;
        v->color[3] = alpha;
    }
}

static void
drawBranch(NSRect* line, Rotator r0, Rotator r1, unsigned int depth, unsigned int depthLeft, float* color, FCDrawContext *ctx)
{
    NSPoint p2 = NSMakePoint(
            line->origin.x + line->size.width,
            line->origin.y + line->size.height);

    if (depthLeft >= 1) {
        NSRect newLine;
        newLine.origin = p2;
        float newColor[3];
        newColor[1] = .92 * color[1];

        newLine.size = rotateSize(r0, line->size);
        newColor[0] = ColorAdjustment * color[0];
        newColor[2] = .1 + ColorAdjustment * color[2];
        drawBranch(&newLine, r0, r1, depth + 1, depthLeft - 1, newColor, ctx);

        newLine.size = rotateSize(r1, line->size);
        newColor[0] = .1 + ColorAdjustment * color[0];
        newColor[2] = ColorAdjustment * color[2];
        drawBranch(&newLine, r0, r1, depth + 1, depthLeft - 1, newColor, ctx);
    }

    if (depth == 0) {
        // The root branch starts at the center of the bounds, not its corner.
        emitSegment(ctx,
            line->origin.x + line->size.width * .5,
            line->origin.y + line->size.height * .5,
            p2.x, p2.y, color, alphaForDepth[depth]);
    } else
        emitSegment(ctx, line->origin.x, line->origin.y, p2.x, p2.y,
            color, alphaForDepth[depth]);
}

@interface FractalClockView () <MTKViewDelegate>
{
    MTKView *mtkView;
    id<MTLDevice> device;
    id<MTLCommandQueue> commandQueue;
    id<MTLRenderPipelineState> pipeline;
    id<MTLBuffer> vertexBuffer; // MTLBuffer is a protocol, not a class
    id<MTLTexture> msaaTexture; // cached at drawable size for the 4x resolve
}
@end

@implementation FractalClockView

+ (void)initialize;
{
    alphaForDepth[0] = 1;
    for (int i = 1; i < MaxDepth; ++i)
        alphaForDepth[i] = pow(i, -1.0);
}

- (void)updateClockModeForFrame:(NSRect)frame
{
    if (!clockCanInferMode || clockMode != FCClockModeUnknown)
        return;

    FCClockMode mode = FCClockModeForFrame(frame);
    if (mode == FCClockModeUnknown)
        return;

    // Keep the mode for the lifetime of this view.  In particular, a later
    // full-screen resize must not turn a normal-time clock into a 6x preview.
    clockMode = mode;
    clockCanInferMode = NO;
}

- (id)initWithFrame:(NSRect)frame isPreview:(BOOL)isPreview
{
    BOOL useGeometry = FCIsCatalinaOrLater();
    FCClockMode mode;
    if (!useGeometry) {
        mode = isPreview ? FCClockModePreview : FCClockModeFullScreen;
    } else {
        mode = FCClockModeForFrame(frame);
        // A host-provided NO is useful evidence for an otherwise ambiguous
        // frame.  The incorrect YES values are the ones being worked around.
        if (mode == FCClockModeUnknown && !isPreview)
            mode = FCClockModeFullScreen;
    }

    // Pass the corrected value to the superclass as well as using it below.
    self = [super initWithFrame:frame isPreview:(mode == FCClockModePreview)];
    if (self == nil)
        return nil;

    clockMode = mode;
    clockCanInferMode = useGeometry && mode == FCClockModeUnknown;
    [self updateClockModeForFrame:[self frame]];
        
    [self setAnimationTimeInterval:1./FramesPerSecond];
    
    return self;
}

- (void)setFrame:(NSRect)frame
{
    [super setFrame:frame];
    [self updateClockModeForFrame:frame];
}

- (void)setFrameSize:(NSSize)size
{
    [super setFrameSize:size];
    [self updateClockModeForFrame:[self frame]];
}

- (void)dealloc;
{
    mtkView.delegate = nil;
    [mtkView release];
    [vertexBuffer release];
    [msaaTexture release];
    [pipeline release];
    [commandQueue release];
    [device release];
    [super dealloc];
}

- (BOOL)buildRenderPipeline
{
    // A screen saver runs inside a host application, so +[NSBundle mainBundle]
    // is the host's bundle.  This saver's own bundle holds the shader.
    NSBundle *bundle = [NSBundle bundleForClass:[self class]];
    NSError *error = nil;
    id<MTLLibrary> library = nil;

    // Xcode builds compile FractalClockShaders.metal into default.metallib.
    NSString *libraryPath = [bundle pathForResource:@"default" ofType:@"metallib"];
    if (libraryPath != nil) {
        library = [device newLibraryWithFile:libraryPath error:&error];
        if (library == nil)
            NSLog(@"FractalClock: could not load %@: %@", libraryPath, error);
    }

    if (library == nil) {
        // Builds with only the Xcode Command Line Tools ship the shader as
        // source instead -- the metal compiler does not come with the Command
        // Line Tools -- so compile it here, once, on first use.
        NSString *shaderPath = [bundle pathForResource:@"FractalClockShaders" ofType:@"metal"];
        if (shaderPath == nil) {
            NSLog(@"FractalClock: neither default.metallib nor FractalClockShaders.metal is in %@", bundle.bundlePath);
            return NO;
        }

        NSString *source = [NSString stringWithContentsOfFile:shaderPath encoding:NSUTF8StringEncoding error:&error];
        if (source == nil) {
            NSLog(@"FractalClock: could not read %@: %@", shaderPath, error);
            return NO;
        }

        library = [device newLibraryWithSource:source options:nil error:&error];
        if (library == nil) {
            NSLog(@"FractalClock: could not compile FractalClockShaders.metal: %@", error);
            return NO;
        }
    }

    id<MTLFunction> vertexFunction = [library newFunctionWithName:@"fc_vertex"];
    id<MTLFunction> fragmentFunction = [library newFunctionWithName:@"fc_fragment"];
    [library release];
    if (vertexFunction == nil || fragmentFunction == nil) {
        NSLog(@"FractalClock: the shader must define fc_vertex and fc_fragment");
        [vertexFunction release];
        [fragmentFunction release];
        return NO;
    }

    MTLRenderPipelineDescriptor *descriptor = [[MTLRenderPipelineDescriptor alloc] init];
    descriptor.label = @"FractalClock";
    descriptor.vertexFunction = vertexFunction;
    descriptor.fragmentFunction = fragmentFunction;
    descriptor.colorAttachments[0].pixelFormat = mtkView.colorPixelFormat;
    descriptor.sampleCount = mtkView.sampleCount;
    // Same blending as the old glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA).
    descriptor.colorAttachments[0].blendingEnabled = YES;
    descriptor.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
    descriptor.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
    descriptor.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    descriptor.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
    descriptor.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorSourceAlpha;
    descriptor.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;

    pipeline = [device newRenderPipelineStateWithDescriptor:descriptor error:&error];
    [descriptor release];
    [vertexFunction release];
    [fragmentFunction release];
    if (pipeline == nil) {
        NSLog(@"FractalClock: could not create the render pipeline: %@", error);
        return NO;
    }
    return YES;
}

- (void)startAnimation
{
    [super startAnimation];
        
    ++viewsCount;
    totalPixelCount += [self bounds].size.width * [self bounds].size.height;

    targetDepth = 4;
    framesBetweenDepthChanges = FramesPerSecond;
    accumulatedFrames = 0;
    accumulatedSeconds = 0;

    if (mtkView != nil)
        return;

    device = MTLCreateSystemDefaultDevice();
    if (device == nil) {
        NSLog(@"FractalClock: this machine has no Metal device; the saver will show nothing.");
        return;
    }

    commandQueue = [device newCommandQueue];

    mtkView = [[MTKView alloc] initWithFrame:[self bounds] device:device];
    mtkView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    mtkView.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
    mtkView.sampleCount = 4; // match the old GL_LINE_SMOOTH antialiasing
    mtkView.clearColor = MTLClearColorMake(0., 0., 0., 1.);
    // animateOneFrame draws synchronously; MTKView must not draw on its own.
    mtkView.paused = YES;
    mtkView.delegate = self;
    [self addSubview:mtkView];

    if (![self buildRenderPipeline])
        NSLog(@"FractalClock: fractal rendering is disabled until this is fixed.");
}

- (void)stopAnimation
{
    [super stopAnimation];
    --viewsCount;
    if (viewsCount == 0)
        totalPixelCount = 0;
    else
        totalPixelCount -= [self bounds].size.width * [self bounds].size.height;
}

- (BOOL)isOpaque;
{
    return YES;
}

- (void)drawInMTKView:(MTKView *)view
{
    static BOOL loggedNoPipeline, loggedBadBounds, loggedNoDrawable, loggedNoMsaa;
    static NSUInteger frameNumber;

    ++frameNumber;
    if (frameNumber <= 5 || frameNumber % 48 == 0)
        NSLog(@"FractalClock: frame %lu start", (unsigned long)frameNumber);

    if (pipeline == nil || commandQueue == nil) {
        // startAnimation hasn't built the pipeline (or there is no Metal device).
        if (!loggedNoPipeline) {
            loggedNoPipeline = YES;
            NSLog(@"FractalClock: not drawing (pipeline=%@ commandQueue=%@)", pipeline, commandQueue);
        }
        return;
    }

    NSRect bounds = [self bounds];
    if (bounds.size.width < 1 || bounds.size.height < 1) {
        if (!loggedBadBounds) {
            loggedBadBounds = YES;
            NSLog(@"FractalClock: not drawing (saver bounds %g x %g)", bounds.size.width, bounds.size.height);
        }
        return;
    }

    // Manage the CAMetalLayer drawable directly.  MTKView's
    // currentDrawable/currentRenderPassDescriptor belong to the view's own
    // display cycle, which never runs while the view is paused and drawing is
    // driven synchronously from animateOneFrame -- going through them again
    // after the first frame is what left the saver frozen on frame one.
    CAMetalLayer *layer = (CAMetalLayer *)view.layer;
    CGFloat scale = layer.contentsScale;
    if (scale <= 0)
        scale = 1.0;
    CGSize drawableSize = CGSizeMake(bounds.size.width * scale, bounds.size.height * scale);
    if (layer.drawableSize.width != drawableSize.width || layer.drawableSize.height != drawableSize.height)
        layer.drawableSize = drawableSize;

    if (msaaTexture == nil
        || msaaTexture.width != (NSUInteger)drawableSize.width
        || msaaTexture.height != (NSUInteger)drawableSize.height) {
        [msaaTexture release];
        msaaTexture = nil;
        MTLTextureDescriptor *desc = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:view.colorPixelFormat
                                         width:(NSUInteger)drawableSize.width
                                        height:(NSUInteger)drawableSize.height
                                     mipmapped:NO];
        desc.textureType = MTLTextureType2DMultisample;
        desc.sampleCount = view.sampleCount;
        desc.usage = MTLTextureUsageRenderTarget;
        desc.storageMode = MTLStorageModePrivate;
        msaaTexture = [device newTextureWithDescriptor:desc];
        if (msaaTexture == nil) {
            if (!loggedNoMsaa) {
                loggedNoMsaa = YES;
                NSLog(@"FractalClock: could not create %lux%lu MSAA texture",
                    (unsigned long)drawableSize.width, (unsigned long)drawableSize.height);
            }
            return;
        }
    }

    id<CAMetalDrawable> drawable = [layer nextDrawable];
    if (drawable == nil) {
        if (!loggedNoDrawable) {
            loggedNoDrawable = YES;
            NSLog(@"FractalClock: not drawing (no drawable; layer %g x %g)",
                layer.drawableSize.width, layer.drawableSize.height);
        }
        return;
    }

    MTLRenderPassDescriptor *renderPass = [MTLRenderPassDescriptor renderPassDescriptor];
    renderPass.colorAttachments[0].texture = msaaTexture;
    renderPass.colorAttachments[0].loadAction = MTLLoadActionClear;
    renderPass.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
    renderPass.colorAttachments[0].clearColor = MTLClearColorMake(0., 0., 0., 1.);
    renderPass.colorAttachments[0].resolveTexture = drawable.texture;

    NSTimeInterval startTime = [NSDate timeIntervalSinceReferenceDate];

    Rotator r0;
    Rotator r1;
    NSRect root = getRootAndRotators(clockMode == FCClockModePreview, bounds, r0, r1);

    // The recursion walks branches in pairs, so the tree has 2^(depth+1)-1
    // segments and each segment needs 6 vertices.
    unsigned int capDepth = targetDepth;
    if (capDepth > MaxAllocatedDepth)
        capDepth = MaxAllocatedDepth;
    NSUInteger maxVertices = ((NSUInteger)((1u << (capDepth + 1)) - 1)) * 6;
    NSUInteger needed = maxVertices * sizeof(FCVertex);
    if (vertexBuffer == nil || vertexBuffer.length < needed) {
        [vertexBuffer release];
        // Shared storage is the one mode every Metal device supports (including
        // the integrated GPUs of older Macs such as El Capitan-era hardware), and
        // unlike Managed it needs no explicit CPU->GPU synchronization.
        vertexBuffer = [device newBufferWithLength:needed options:MTLResourceStorageModeShared];
        if (vertexBuffer == nil)
            return;
    }

    FCDrawContext ctx;
    ctx.vertices = (FCVertex *)vertexBuffer.contents;
    ctx.count = 0;
    ctx.capacity = vertexBuffer.length / sizeof(FCVertex);
    ctx.halfWidth = LineWidth * .5;
    ctx.scaleX = 2.f / (float)bounds.size.width;
    ctx.scaleY = 2.f / (float)bounds.size.height;

    static float rootColor[3] = { 1, 1, 1 };
    drawBranch(&root, r0, r1, 0, targetDepth, rootColor, &ctx);

    if (ctx.count > 0 && vertexBuffer.storageMode == MTLStorageModeManaged)
        [vertexBuffer didModifyRange:NSMakeRange(0, ctx.count * sizeof(FCVertex))];

    id<MTLCommandBuffer> commandBuffer = [commandQueue commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [commandBuffer renderCommandEncoderWithDescriptor:renderPass];
    [encoder setRenderPipelineState:pipeline];
    [encoder setVertexBuffer:vertexBuffer offset:0 atIndex:0];
    if (ctx.count > 0)
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:ctx.count];
    [encoder endEncoding];
    // Without presentDrawable: the rendered texture never reaches the screen
    // and the saver stays black no matter what was drawn.
    [commandBuffer presentDrawable:drawable];
    [commandBuffer commit];
    // The old renderer called glFinish() and timed the frame the same way.
    [commandBuffer waitUntilCompleted];

    if (frameNumber <= 5 || frameNumber % 48 == 0)
        NSLog(@"FractalClock: frame %lu done (%lu vertices)",
            (unsigned long)frameNumber, (unsigned long)ctx.count);

    NSTimeInterval endTime = [NSDate timeIntervalSinceReferenceDate];

    accumulatedSeconds += endTime - startTime;
    ++accumulatedFrames;
    if (accumulatedFrames >= framesBetweenDepthChanges * viewsCount) {
        double framesPerSecond = accumulatedFrames / (viewsCount * accumulatedSeconds);
        accumulatedFrames = 0;
        accumulatedSeconds = 0;
        framesBetweenDepthChanges *= 1.0;
        
        if (framesPerSecond > 2.5*FramesPerSecond)
            ++targetDepth;
        else if (framesPerSecond < 1.5*FramesPerSecond)
            --targetDepth;
        
        double maxDepth = ceil(log2(sqrt(totalPixelCount)));
        if (targetDepth > maxDepth)
            targetDepth = maxDepth;
    }
}

- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size
{
    // Nothing to do: the vertex buffer maps points to clip space per frame.
}

- (void)animateOneFrame
{
    if (mtkView == nil)
        return;
    // startAnimation can run before the saver view has been laid out, so keep
    // the Metal view matched to the saver view's bounds.
    NSRect bounds = [self bounds];
    if (!NSEqualRects(mtkView.frame, bounds))
        mtkView.frame = bounds;
    // The screen saver's timer is the frame clock: draw synchronously instead
    // of relying on -[MTKView setNeedsDisplay] plumbing.
    [self drawInMTKView:mtkView];
}

- (BOOL)hasConfigureSheet
{
    return NO;
}

- (NSWindow*)configureSheet
{
    return nil;
}

@end
