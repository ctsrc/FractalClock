# Build FractalClock.saver using only the Xcode Command Line Tools.
#
#   make                 automatic host-appropriate release build
#   make CONFIG=Debug    debug build   -> build/Debug/FractalClock.saver
#   make install         build and copy the saver to ~/Library/Screen Savers/
#   make clean           remove the build directory
#
# The full Xcode application (and therefore xcodebuild) is not required;
# only the Command Line Tools are -- they ship the Swift compiler (swiftc).
# Install them with:
#
#   xcode-select --install
#
# Useful overrides:
#
#   make ARCHS="x86_64 arm64"    build a universal binary (default: host arch)
#   make LEGACY_OS=10.11         optional explicit El Capitan override
#   make DEPLOYMENT_TARGET=10.15 ARM64_DEPLOYMENT_TARGET=11.0
#   make SDKROOT=/path/MacOSX10.12.sdk optional SDK override
#   make CODESIGN_IDENTITY="..." sign with a specific identity (default: ad-hoc)

CONFIG        ?= Release
PRODUCT_NAME  := FractalClock

# Resolve the Swift compiler, lipo, and SDK through xcrun, which is part of
# the Command Line Tools and works whether or not full Xcode is installed.
# SDKROOT can be overridden with a path to an older/newer SDK when required.
SWIFTC  := $(shell xcrun --find swiftc 2>/dev/null)
LIPO    := $(shell xcrun --find lipo 2>/dev/null)
SDKROOT ?= $(shell xcrun --sdk macosx --show-sdk-path 2>/dev/null)

# Swift 3.0.2 does not understand -swift-version, and Swift 5 removed Swift 3
# mode.  Inspect the compiler's version instead of probing with a flag that
# the old compiler would reject.  The version output is, for example,
# "Apple Swift version 3.0.2" or "Apple Swift version 5.10".
SWIFT_VERSION_MAJOR := $(if $(SWIFTC),$(shell "$(SWIFTC)" --version 2>&1 | sed -n 's/.*Swift version \([0-9][0-9]*\)\..*/\1/p' | head -n 1),)

# Plain `make` should select the El Capitan configuration without requiring a
# command-line variable.  sw_vers reports, for example, 10.11.6 on El Capitan.
# Restrict the automatic legacy choice to Swift 3; newer compilers retain the
# modern deployment target even if a custom toolchain is installed on 10.11.
# The fallback preserves the existing 10.12 default when sw_vers is unavailable.
HOST_OS_VERSION := $(shell sw_vers -productVersion 2>/dev/null)
LEGACY_OS     ?= $(if $(and $(filter 3,$(SWIFT_VERSION_MAJOR)),$(filter 10.11%,$(HOST_OS_VERSION))),10.11,10.12)

# Keep the old toolchain build small and x86_64-only.  Newer compilers retain
# the existing deployment target and host-architecture default.  arm64 first
# shipped with macOS 11, so it needs its own target in a universal build.
ifeq ($(SWIFT_VERSION_MAJOR),3)
DEPLOYMENT_TARGET ?= $(LEGACY_OS)
ARCHS             ?= x86_64
SWIFT_LANGUAGE_FLAGS :=
LEGACY_SWIFT      := 1
else ifeq ($(SWIFT_VERSION_MAJOR),4)
DEPLOYMENT_TARGET ?= 10.15
ARCHS             ?= $(shell uname -m)
SWIFT_LANGUAGE_FLAGS := -swift-version 4
LEGACY_SWIFT      := 0
else
DEPLOYMENT_TARGET ?= 10.15
ARCHS             ?= $(shell uname -m)
SWIFT_LANGUAGE_FLAGS := -swift-version 5
LEGACY_SWIFT      := 0
endif
ARM64_DEPLOYMENT_TARGET ?= 11.0

# Swift 3.0.2 requires a 10.12-or-newer SDK, even when the deployment target
# is 10.11. Use SDKROOT to select that SDK explicitly if xcrun finds another
# one. The 10.11 bundle embeds the matching Swift 3 runtime and uses paths
# relative to the bundle; this packaging aid is not a runtime guarantee.
EMBED_SWIFT_RUNTIME ?= $(if $(and $(filter 3,$(SWIFT_VERSION_MAJOR)),$(filter 10.11%,$(DEPLOYMENT_TARGET))),1,0)
SWIFT_RUNTIME_DIR ?= $(dir $(SWIFTC))../lib/swift/macosx
ifeq ($(EMBED_SWIFT_RUNTIME),1)
SWIFT_RPATH_FLAGS := -Xlinker -rpath -Xlinker @loader_path/../Frameworks -Xlinker -rpath -Xlinker @executable_path/../Frameworks
endif

# Abort with a helpful message instead of a confusing shell error when the
# Command Line Tools are missing.  Only build recipes expand this, so
# "make clean" still works without them.
NEED_TOOLS = $(if $(and $(SWIFTC),$(LIPO),$(SDKROOT)),,$(error Xcode Command Line Tools not found; install them with 'xcode-select --install'))
CHECK_SWIFT_VERSION = $(if $(SWIFT_VERSION_MAJOR),,$(error Could not determine the Swift compiler version; check '$(SWIFTC) --version'))
CHECK_LEGACY_OS = $(if $(filter 10.11%,$(LEGACY_OS)),$(if $(filter 3,$(SWIFT_VERSION_MAJOR)),,$(error LEGACY_OS=10.11 requires Swift 3.0.2; select an Xcode 8.2.1 toolchain)),)

# Mirror the Xcode project's Swift optimization settings.  Swift 3 uses its
# default language mode; Swift 4 and 5 use explicit, supported language modes.
ifeq ($(CONFIG),Debug)
SWIFTFLAGS := $(SWIFT_LANGUAGE_FLAGS) -Onone -g
else
SWIFTFLAGS := $(SWIFT_LANGUAGE_FLAGS) -O
endif
FRAMEWORKS := -framework Cocoa -framework ScreenSaver -framework Metal -framework MetalKit -framework QuartzCore

CODESIGN_IDENTITY ?= -

# Keep the El Capitan output separate so switching legacy targets cannot
# accidentally reuse a binary built for a different deployment target.
BUILD_SUFFIX := $(if $(filter 10.11%,$(DEPLOYMENT_TARGET)),-macos10.11,)
BUILD_DIR    := build/$(CONFIG)$(BUILD_SUFFIX)
SAVER        := $(BUILD_DIR)/$(PRODUCT_NAME).saver
EXECUTABLE   := $(SAVER)/Contents/MacOS/$(PRODUCT_NAME)
INFO_PLIST   := $(SAVER)/Contents/Info.plist
STRINGS      := $(SAVER)/Contents/Resources/English.lproj/InfoPlist.strings
# The shader ships as source and is compiled at runtime, so no Metal
# toolchain (which the Command Line Tools do not include) is needed to build.
SHADER       := FractalClockShaders.metal
SHADER_RES   := $(SAVER)/Contents/Resources/$(SHADER)
BUNDLE_PARTS := $(INFO_PLIST) $(EXECUTABLE) $(STRINGS) $(SHADER_RES)

SOURCES := FractalClockView.swift
# swiftc cannot emit every architecture in one run, so build one binary per
# architecture and lipo them together into the bundle executable.
ARCH_BINS := $(foreach arch,$(ARCHS),$(BUILD_DIR)/$(PRODUCT_NAME).$(arch))

# A single-architecture build is just a copy; lipo needs two or more inputs.
ifeq ($(words $(ARCHS)),1)
LINK_EXECUTABLE = cp "$(ARCH_BINS)" "$@"
else
LINK_EXECUTABLE = "$(LIPO)" -create $(ARCH_BINS) -output "$@"
endif

# Xcode and swiftc both require arm64 to have a macOS 11 or later target.
# The x86_64 slice keeps DEPLOYMENT_TARGET.
deployment_target_for = $(if $(filter arm64,$1),$(ARM64_DEPLOYMENT_TARGET),$(DEPLOYMENT_TARGET))

.SUFFIXES:
.DEFAULT_GOAL := all
.PHONY: all install clean embed-swift-runtime

# El Capitan does not provide the matching Swift 3 runtime to a screen-saver
# host. Copy the libraries into the legacy bundle and sign them before
# signing the bundle itself. The runtime directory can be overridden for a
# custom toolchain; both macosx/ and macosx/x86_64/ layouts are supported.
embed-swift-runtime: $(EXECUTABLE)
	@if [ "$(EMBED_SWIFT_RUNTIME)" = "1" ]; then \
		set -e; \
		runtime_dir="$(SWIFT_RUNTIME_DIR)"; \
		if [ ! -f "$$runtime_dir/libswiftCore.dylib" ] && [ -f "$$runtime_dir/x86_64/libswiftCore.dylib" ]; then \
			runtime_dir="$$runtime_dir/x86_64"; \
		fi; \
		if [ ! -f "$$runtime_dir/libswiftCore.dylib" ]; then \
			echo "Swift 3 runtime not found in '$$runtime_dir'; set SWIFT_RUNTIME_DIR" >&2; \
			exit 1; \
		fi; \
		mkdir -p "$(SAVER)/Contents/Frameworks"; \
		cp "$$runtime_dir"/libswift*.dylib "$(SAVER)/Contents/Frameworks/"; \
		for library in "$(SAVER)/Contents/Frameworks"/libswift*.dylib; do \
			codesign --force --sign "$(CODESIGN_IDENTITY)" "$$library"; \
		done; \
	fi

all: $(BUNDLE_PARTS) embed-swift-runtime
	@codesign --force --sign "$(CODESIGN_IDENTITY)" "$(SAVER)"
	@if [ "$(LEGACY_SWIFT)" = "1" ]; then echo "warning: the Swift 3/macOS $(DEPLOYMENT_TARGET) build requires screen-saver runtime testing on the target OS"; fi
	@echo "Built $(SAVER) ($(CONFIG))"

# Compile and link one Mach-O bundle (mh_bundle) per architecture.  That is
# the format a .saver contains; swiftc produces it with -emit-library
# -Xlinker -bundle, and it needs no main because it is a library.
$(BUILD_DIR)/$(PRODUCT_NAME).%: $(SOURCES) Makefile
	$(NEED_TOOLS)
	$(CHECK_SWIFT_VERSION)
	$(CHECK_LEGACY_OS)
	$(if $(and $(filter 1,$(LEGACY_SWIFT)),$(filter arm64,$*)),$(error Swift 3.0.2 cannot build an arm64 slice; use a modern toolchain or ARCHS=x86_64),)
	@mkdir -p "$(dir $@)"
	"$(SWIFTC)" -target "$*-apple-macosx$(call deployment_target_for,$*)" -sdk "$(SDKROOT)" -module-name "$(PRODUCT_NAME)" $(SWIFTFLAGS) -emit-library -Xlinker -bundle -o "$@" $(FRAMEWORKS) $(SWIFT_RPATH_FLAGS) $(SOURCES)

$(EXECUTABLE): $(ARCH_BINS)
	$(NEED_TOOLS)
	@mkdir -p "$(dir $@)"
	@$(LINK_EXECUTABLE)

$(INFO_PLIST): Info.plist
	@mkdir -p "$(dir $@)"
	sed -e 's/$${PRODUCT_NAME}/$(PRODUCT_NAME)/g' -e 's/$${EXECUTABLE_NAME}/$(PRODUCT_NAME)/g' "$<" > "$@"

$(STRINGS): English.lproj/InfoPlist.strings
	@mkdir -p "$(dir $@)"
	cp "$<" "$@"

$(SHADER_RES): $(SHADER)
	@mkdir -p "$(dir $@)"
	cp "$<" "$@"

install: all
	@mkdir -p "$(HOME)/Library/Screen Savers"
	@rm -rf "$(HOME)/Library/Screen Savers/$(PRODUCT_NAME).saver"
	@cp -R "$(SAVER)" "$(HOME)/Library/Screen Savers/"
	@echo "Installed to $(HOME)/Library/Screen Savers/$(PRODUCT_NAME).saver"

clean:
	rm -rf build
