#!/bin/bash
# Builds NotchIsland.app into ~/Applications and opens it. Needs macOS 14 or later.
set -euo pipefail
cd "$(dirname "$0")"

if ! xcode-select -p >/dev/null 2>&1; then
  echo "Apple's command line tools are missing. Run: xcode-select --install"
  exit 1
fi

BUILD="$(mktemp -d)"
trap 'rm -rf "$BUILD"' EXIT
APP="$BUILD/NotchIsland.app"
mkdir -p "$APP/Contents/MacOS"

echo "Compiling..."
xcrun swiftc -O -parse-as-library -swift-version 5 \
  -target "$(uname -m)-apple-macos14.0" \
  NotchIsland.swift -o "$APP/Contents/MacOS/NotchIsland"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>NotchIsland</string>
  <key>CFBundleIdentifier</key><string>local.notchisland</string>
  <key>CFBundleName</key><string>NotchIsland</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>3.3.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Lets the island control your music, find its cover and open the tab that is playing.</string>
  <key>NSCameraUsageDescription</key><string>Shows you in the camera mirror. Nothing is recorded.</string>
</dict></plist>
PLIST

codesign --force --sign - "$APP"

DEST="$HOME/Applications/NotchIsland.app"
mkdir -p "$HOME/Applications"
pkill -x NotchIsland || true
rm -rf "$DEST"
cp -R "$APP" "$DEST"
open "$DEST"
echo "Running. Move the pointer to the notch to open it."
