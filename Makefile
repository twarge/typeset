# Builds are identical to pressing Build in Xcode: plain xcodebuild against
# the shared scheme, default derived data, automatic signing — no overrides.
# The Xcode project builds its own dependency (the TypesetLang.xcframework
# from the Rust FFI crate), so a fresh clone builds from scratch with a bare
# `make`.

SCHEME := Typeset
CONFIGURATION := Debug

.PHONY: all icons macos ios screenshots clean

all: macos

# Regenerates the app icon artwork. The generated files are
# committed, so this is only needed after changing the icon design — builds
# never depend on it (nor does Xcode's).
icons:
	swift Scripts/generate-icons.swift

macos:
	xcodebuild build -scheme $(SCHEME) -configuration $(CONFIGURATION) -destination 'platform=macOS'

ios:
	xcodebuild build -scheme $(SCHEME) -configuration $(CONFIGURATION) -destination 'generic/platform=iOS Simulator'

# Captures the screenshots README.md shows, light and dark, on iPhone, iPad
# and Mac, into docs/screenshots: see Scripts/screenshots.sh. The Mac shots
# take the screen for a few seconds each.
screenshots:
	Scripts/screenshots.sh --install

clean:
	xcodebuild clean -scheme $(SCHEME) -configuration $(CONFIGURATION) -destination 'platform=macOS'
	xcodebuild clean -scheme $(SCHEME) -configuration $(CONFIGURATION) -destination 'generic/platform=iOS Simulator'
