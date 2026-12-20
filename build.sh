#!/bin/bash
# Builds SaveChat.app into ./build using Apple's Command Line Tools (Xcode not required).
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release

APP="build/SaveChat.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp ".build/release/SaveChat" "$APP/Contents/MacOS/SaveChat"
cp "Resources/Info.plist" "$APP/Contents/Info.plist"

# App icon: turn Resources/AppIcon.png (1024x1024) into AppIcon.icns.
ICONSET="build/AppIcon.iconset"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"
for size in 16 32 128 256 512; do
    sips -z $size $size Resources/AppIcon.png --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -z $double $double Resources/AppIcon.png --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET"

# Ad-hoc signature so macOS privacy permissions (Full Disk Access, Contacts) can attach to the app.
codesign --force --deep --sign - "$APP"

echo ""
echo "Built $APP"
echo "Move it to Applications with:  cp -R \"$APP\" /Applications/"
