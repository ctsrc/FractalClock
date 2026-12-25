# Build FractalClock.saver using only the Xcode Command Line Tools.
#
#   make                 release build -> build/Release/FractalClock.saver
#   make CONFIG=Debug    debug build   -> build/Debug/FractalClock.saver
#   make install         build and copy the saver to ~/Library/Screen Savers/
#   make clean           remove the build directory
#
# The full Xcode application (and therefore xcodebuild) is not required;
# only the Command Line Tools are.  Install them with:
#
#   xcode-select --install
#
# Useful overrides:
#
#   make ARCHS="x86_64 arm64"    build a universal binary (default: host arch)
#   make CODESIGN_IDENTITY="..." sign with a specific identity (default: ad-hoc)

CONFIG        ?= Release
PRODUCT_NAME  := FractalClock

# Lowest macOS version the saver runs on (El Capitan).  Metal and MetalKit are
# available from 10.11; newer hosts run the same binary unchanged.  Keep this in
# sync with the minimum the code is tested against.
DEPLOYMENT_TARGET ?= 10.11
ARCHS             ?= $(shell uname -m)
ARCHFLAGS         := $(foreach arch,$(ARCHS),-arch $(arch))

# Resolve the compiler and SDK through xcrun, which is part of the Command
# Line Tools and works whether or not full Xcode is installed.
CLANG   := $(shell xcrun --sdk macosx --find clang 2>/dev/null)
SDKROOT := $(shell xcrun --sdk macosx --show-sdk-path 2>/dev/null)

# Abort with a helpful message instead of a confusing shell error when the
# Command Line Tools are missing.  Only build recipes expand this, so
# "make clean" still works without them.
NEED_TOOLS = $(if $(and $(CLANG),$(SDKROOT)),,$(error Xcode Command Line Tools not found; install them with 'xcode-select --install'))

# Mirror the Xcode project's build settings.
ifeq ($(CONFIG),Debug)
OPTFLAGS := -O0 -g
else
OPTFLAGS := -O3
endif
WARNFLAGS   := -Wreturn-type -Wunused-variable
COMMONFLAGS := -std=gnu99 -mmacosx-version-min=$(DEPLOYMENT_TARGET) -fno-objc-arc -ffast-math -fstrict-aliasing $(WARNFLAGS) $(OPTFLAGS)
FRAMEWORKS  := -framework Cocoa -framework ScreenSaver -framework Metal -framework MetalKit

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

SOURCES := FractalClockView.m
HEADERS := FractalClockView.h FractalClock_Prefix.pch
OBJECTS := $(SOURCES:%.m=build/$(CONFIG)/%.o)

.SUFFIXES:
.PHONY: all install clean

all: $(BUNDLE_PARTS)
	@codesign --force --sign "$(CODESIGN_IDENTITY)" "$(SAVER)"
	@echo "Built $(SAVER) ($(CONFIG))"

build/$(CONFIG)/%.o: %.m $(HEADERS)
	$(NEED_TOOLS)
	@mkdir -p "$(dir $@)"
	"$(CLANG)" $(ARCHFLAGS) -isysroot "$(SDKROOT)" $(COMMONFLAGS) -include FractalClock_Prefix.pch -c "$<" -o "$@"

$(EXECUTABLE): $(OBJECTS)
	$(NEED_TOOLS)
	@mkdir -p "$(dir $@)"
	"$(CLANG)" $(ARCHFLAGS) -isysroot "$(SDKROOT)" -mmacosx-version-min=$(DEPLOYMENT_TARGET) -bundle -o "$@" $(OBJECTS) $(FRAMEWORKS)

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
