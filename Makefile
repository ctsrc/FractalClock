# Build FractalClock.saver using only the Xcode Command Line Tools.
#
#   make                 release build -> build/Release/FractalClock.saver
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
#   make CODESIGN_IDENTITY="..." sign with a specific identity (default: ad-hoc)

CONFIG        ?= Release
PRODUCT_NAME  := FractalClock

# Match the Xcode project's deployment target; default to the host arch.
DEPLOYMENT_TARGET ?= 10.15
ARCHS             ?= $(shell uname -m)

# Resolve the Swift compiler, lipo, and SDK through xcrun, which is part of
# the Command Line Tools and works whether or not full Xcode is installed.
SWIFTC  := $(shell xcrun --find swiftc 2>/dev/null)
LIPO    := $(shell xcrun --find lipo 2>/dev/null)
SDKROOT := $(shell xcrun --sdk macosx --show-sdk-path 2>/dev/null)

# Abort with a helpful message instead of a confusing shell error when the
# Command Line Tools are missing.  Only build recipes expand this, so
# "make clean" still works without them.
NEED_TOOLS = $(if $(and $(SWIFTC),$(LIPO),$(SDKROOT)),,$(error Xcode Command Line Tools not found; install them with 'xcode-select --install'))

# Mirror the Xcode project's Swift build settings.
ifeq ($(CONFIG),Debug)
SWIFTFLAGS := -swift-version 5 -Onone -g
else
SWIFTFLAGS := -swift-version 5 -O
endif
FRAMEWORKS := -framework Cocoa -framework ScreenSaver -framework Metal -framework MetalKit -framework QuartzCore

CODESIGN_IDENTITY ?= -

SAVER        := build/$(CONFIG)/$(PRODUCT_NAME).saver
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
ARCH_BINS := $(foreach arch,$(ARCHS),build/$(CONFIG)/$(PRODUCT_NAME).$(arch))

# A single-architecture build is just a copy; lipo needs two or more inputs.
ifeq ($(words $(ARCHS)),1)
LINK_EXECUTABLE = cp "$(ARCH_BINS)" "$@"
else
LINK_EXECUTABLE = "$(LIPO)" -create $(ARCH_BINS) -output "$@"
endif

.SUFFIXES:
.PHONY: all install clean

all: $(BUNDLE_PARTS)
	@codesign --force --sign "$(CODESIGN_IDENTITY)" "$(SAVER)"
	@echo "Built $(SAVER) ($(CONFIG))"

# Compile and link one Mach-O bundle (mh_bundle) per architecture.  That is
# the format a .saver contains; swiftc produces it with -emit-library
# -Xlinker -bundle, and it needs no main because it is a library.
build/$(CONFIG)/$(PRODUCT_NAME).%: $(SOURCES) Makefile
	$(NEED_TOOLS)
	@mkdir -p "$(dir $@)"
	"$(SWIFTC)" -target "$*-apple-macosx$(DEPLOYMENT_TARGET)" -sdk "$(SDKROOT)" -module-name "$(PRODUCT_NAME)" $(SWIFTFLAGS) -emit-library -Xlinker -bundle -o "$@" $(FRAMEWORKS) $(SOURCES)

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
