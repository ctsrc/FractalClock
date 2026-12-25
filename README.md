# Fractal Clock Screen Saver for macOS

Fork of https://www.dqd.com/programs/FractalClock/

The screen saver targets macOS 10.15 (Catalina) and later. It is written in Swift. Build it with Xcode on macOS, or with only the Xcode Command Line Tools (see below), then install `FractalClock.saver` by opening the product or copying it to `~/Library/Screen Savers/` (create the folder if needed).

## Building with only the Xcode Command Line Tools

The full Xcode application (and `xcodebuild`) is not required. If you have only the Xcode Command Line Tools — install them with `xcode-select --install` — you can build and install the screen saver from the terminal:

    make            # builds build/Release/FractalClock.saver
    make install    # builds it and copies it to ~/Library/Screen Savers/

Other useful invocations:

    make CONFIG=Debug                # build with debug settings into build/Debug/
    make ARCHS="x86_64 arm64"        # build a universal binary (default: host arch)
    make clean                       # remove the build directory

The Makefile mirrors the Xcode project's build settings (macOS 10.15 deployment target, Swift 5 language mode, `-O` for release builds and `-Onone` for debug builds) and ad-hoc signs the resulting bundle, matching what Xcode does for local runs.

## Rendering

The saver renders with Metal (`MTKView` plus `FractalClockShaders.metal`), replacing the original OpenGL implementation that macOS deprecated in 10.14. Xcode compiles the shader at build time into `default.metallib`; builds with only the Command Line Tools ship the shader as source instead and the saver compiles it the first time it starts, because the Metal compiler does not ship with the Command Line Tools. (On Xcode 26 and later the Metal Toolchain is a separate component: `xcodebuild -downloadComponent MetalToolchain`.)
