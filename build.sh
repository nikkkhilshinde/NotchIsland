#!/bin/bash
# Builds NotchIsland. Needs Apple's command line tools and macOS 14 or later.
#   bash build.sh         build for this Mac, install in ~/Applications and open it
#   bash build.sh --zip   build for Apple silicon and Intel, and write NotchIsland.zip
set -euo pipefail
cd "$(dirname "$0")"

VERSION="3.6"
if [ -n "${TEST_VERSION:-}" ]; then VERSION=$TEST_VERSION; fi   # only for testing updates
MODE="${1:-}"

if [ -n "$MODE" ] && [ "$MODE" != "--zip" ]; then
  echo "Unknown option: $MODE. Use no option, or --zip."
  exit 1
fi
if ! xcode-select -p >/dev/null 2>&1; then
  echo "Apple's command line tools are missing. Run: xcode-select --install"
  exit 1
fi

BUILD="$(mktemp -d)"
trap 'rm -rf "$BUILD"' EXIT
APP="$BUILD/NotchIsland.app"
mkdir -p "$APP/Contents/MacOS"

if [ "$MODE" = "--zip" ]; then ARCHS="arm64 x86_64"; else ARCHS="$(uname -m)"; fi
PARTS=()
for ARCH in $ARCHS; do
  echo "Compiling for $ARCH..."
  xcrun swiftc -O -parse-as-library -swift-version 5 \
    -target "$ARCH-apple-macos14.0" \
    NotchIsland.swift -o "$BUILD/NotchIsland-$ARCH"
  PARTS+=("$BUILD/NotchIsland-$ARCH")
done
xcrun lipo -create "${PARTS[@]}" -output "$APP/Contents/MacOS/NotchIsland"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>NotchIsland</string>
  <key>CFBundleIdentifier</key><string>local.notchisland</string>
  <key>CFBundleName</key><string>NotchIsland</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Lets the island control your music, find its cover and open the tab that is playing.</string>
  <key>NSCameraUsageDescription</key><string>Shows you in the camera mirror. Nothing is recorded.</string>
</dict></plist>
PLIST

codesign --force --sign - "$APP"

if [ "$MODE" = "--zip" ]; then
  rm -f NotchIsland.zip
  ditto -c -k --keepParent "$APP" NotchIsland.zip
  echo "Wrote NotchIsland.zip, version $VERSION."
  exit 0
fi

DEST="$HOME/Applications/NotchIsland.app"
# Replace a downloaded copy rather than leave two.
if [ -w /Applications/NotchIsland.app ]; then DEST="/Applications/NotchIsland.app"; fi
mkdir -p "$(dirname "$DEST")"
pkill -x NotchIsland || true
rm -rf "$DEST"
cp -R "$APP" "$DEST"
open "$DEST"
echo "Running. Move the pointer to the notch to open it."
