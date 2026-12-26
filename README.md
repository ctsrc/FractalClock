# Fractal Clock Screen Saver for macOS

Fork of Rob Mayoff's [Fractal Clock Screen Saver](https://www.dqd.com/programs/FractalClock/).

The screen saver is written in Swift and renders with Metal. Build it with Xcode on macOS, or with only the Xcode Command Line Tools (see below), then install `FractalClock.saver` by opening the product or copying it to `~/Library/Screen Savers/` (create the folder if needed).

The Xcode project remains the modern Swift 5 build with a macOS 10.15 deployment target. The Makefile additionally supports older Command Line Tools, including automatic Swift 3 El Capitan configuration; see the runtime note before installing a legacy build.

## Building with only the Xcode Command Line Tools

The full Xcode application (and `xcodebuild`) is not required. If you have only the Xcode Command Line Tools — install them with `xcode-select --install` — you can build and install the screen saver from the terminal:

    make            # builds the host-appropriate FractalClock.saver
    make install    # builds it and copies it to ~/Library/Screen Savers/

Other useful invocations:

    make CONFIG=Debug                # build with debug settings into build/Debug/
    make ARCHS="x86_64 arm64"        # universal build with a modern toolchain
    make LEGACY_OS=10.11             # optional explicit El Capitan override
    make clean                       # remove the build directory

The Makefile checks the compiler version and host OS. Swift 3 uses its default language mode and an x86_64 target, and does not pass `-swift-version` (which Swift 3.0.2 does not understand). On El Capitan, plain `make` automatically uses a macOS 10.11 target; elsewhere the Swift 3 legacy default remains 10.12. Swift 4 and later use an explicit language mode. Modern universal builds use macOS 10.15 for x86_64 and macOS 11 for arm64; arm64 did not exist before macOS 11. The Makefile rejects an arm64 request from the Swift 3 path rather than producing an invalid slice.

On El Capitan, plain `make` detects macOS 10.11.x and automatically selects the separate `build/<CONFIG>-macos10.11` output directory, an x86_64 macOS 10.11 deployment target, and Swift runtime embedding. No `LEGACY_OS`, `DEPLOYMENT_TARGET`, or `SDKROOT` argument is needed with a normal Command Line Tools installation. The normal SDK and Swift runtime locations are discovered through `xcrun` and `swiftc`; the 10.11 configuration embeds the matching Swift 3 runtime libraries and adds bundle-relative runtime search paths.

Swift 3.0.2 requires a 10.12-or-newer SDK. Custom toolchains may need an explicit SDK or runtime location, which remains available as an override:

    make SDKROOT=/path/to/MacOSX10.12.sdk
    make SWIFT_RUNTIME_DIR=/path/to/swift/runtime

The explicit `LEGACY_OS=10.11` and `DEPLOYMENT_TARGET` overrides also remain available for unusual toolchain setups.

You can override the targets when needed:

    make DEPLOYMENT_TARGET=10.15 ARM64_DEPLOYMENT_TARGET=11.0
    make ARCHS="x86_64 arm64" DEPLOYMENT_TARGET=12.0 ARM64_DEPLOYMENT_TARGET=12.0
    make LEGACY_OS=10.11 SDKROOT=/path/to/MacOSX10.12.sdk

The legacy paths are intentionally Makefile paths; the Xcode project is not being presented as a Swift 3/Xcode 8 project. The project retains standard architectures for modern universal builds.

The Makefile mirrors the Xcode project's optimization settings (`-O` for release and `-Onone -g` for debug) and ad-hoc signs the resulting bundle, matching what Xcode does for local runs.

## Runtime compatibility

A Swift 3/macOS 10.12 build is a **compile-compatibility path**, not a guarantee that its `.saver` can be loaded by macOS 10.12. A screen-saver plug-in runs in a shared host process, so its Swift runtime dependencies must be compatible with that host. The Swift 3/macOS 10.12 configuration does not embed a Swift runtime.

The El Capitan configuration is selected automatically by plain `make` on macOS 10.11 with Swift 3, or explicitly with `LEGACY_OS=10.11`. It uses a 10.12 SDK with a 10.11 deployment target and embeds the matching Swift 3 runtime, but **this still does not prove that Apple’s screen-saver host will load the bundle**. The host may already contain a different Swift runtime. Test the actual bundle on El Capitan in both full-screen and preview modes; if it cannot be loaded safely, a supported 10.11 saver needs a specifically validated legacy runtime strategy or an Objective-C implementation rather than the modern Swift build.

Before installing any legacy build, inspect the actual bundle and its dependencies on the target system (for example, with `codesign --verify --deep` and `otool -L`) and test it in both full-screen and preview modes. Successful compilation alone is not evidence of installable 10.11 or 10.12 screen-saver support.

For the supported modern path, use the system Swift runtime supplied by the host OS and perform the same bundle and runtime checks. Do not bundle a second Swift runtime into the modern saver. The legacy 10.11 runtime embedding described above is a separate compatibility aid, not a guarantee of host compatibility.

## Testing on older macOS

The following results were reported from testing on the target systems:

- **El Capitan:** the reported Swift 3 builds targeting macOS 10.12 and 10.11 built and installed successfully. The test machine had no Metal-capable GPU, so the saver reported that it had no Metal device and rendering on El Capitan could not be verified, including on machines with Metal-capable GPUs. Users of El Capitan without a Metal-capable GPU should consider installing from the **v1.2.x branch** instead. Host loading and rendering of the 10.11 bundle still need validation.
- **Catalina:** a Swift 5 build targeting macOS 10.15 built and installed successfully, and the screen saver ran as expected.

## Rendering

The saver renders with Metal (`MTKView` plus `FractalClockShaders.metal`), replacing the original OpenGL implementation that macOS deprecated in 10.14. The loader first tries a compiled `default.metallib` when Xcode provides one. Command-line builds ship the shader as source instead and compile it on first use, because the Metal compiler does not ship with the Command Line Tools. If the shader is compiled by the Xcode project, the same source fallback remains available when no metallib is present. On Xcode 26 and later the Metal Toolchain is a separate component: `xcodebuild -downloadComponent MetalToolchain`.
