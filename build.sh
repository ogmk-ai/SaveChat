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

# Ad-hoc signature so macOS privacy permissions (Full Disk Access, Contacts) can attach to the app.
codesign --force --deep --sign - "$APP"

echo ""
echo "Built $APP"
echo "Move it to Applications with:  cp -R \"$APP\" /Applications/"
