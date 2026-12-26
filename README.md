# Fractal Clock Screen Saver for macOS

Fork of Rob Mayoff's [Fractal Clock Screen Saver](https://www.dqd.com/programs/FractalClock/).

The screen saver runs on OS X 10.11 (El Capitan) and later. Build it with Xcode on macOS, or with only the Xcode Command Line Tools (see below), then install `FractalClock.saver` by opening the product or copying it to `~/Library/Screen Savers/` (create the folder if needed).

## Building with only the Xcode Command Line Tools

The full Xcode application (and `xcodebuild`) is not required. If you have only the Xcode Command Line Tools — install them with `xcode-select --install` — you can build and install the screen saver from the terminal:

    make            # builds build/Release/FractalClock.saver
    make install    # builds it and copies it to ~/Library/Screen Savers/

Other useful invocations:

    make CONFIG=Debug                # build with debug settings into build/Debug/
    make ARCHS="x86_64 arm64"        # build a universal binary (default: host arch)
    make clean                       # remove the build directory
    make DEPLOYMENT_TARGET=10.15     # override the minimum macOS version

The Makefile mirrors the Xcode project's build settings (`gnu99`, fast math). Its default minimum macOS version is 10.11 when built on El Capitan through Mojave, and 10.15 on Catalina and later, so the same command works on both. The Makefile ad-hoc signs the resulting bundle, matching what Xcode does for local runs. The Xcode project still targets 10.15.
