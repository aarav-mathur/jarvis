#!/bin/zsh
# Builds JARVIS.app and installs it to ~/Applications.
set -e
cd "$(dirname "$0")"
APP=build/JARVIS.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
clang -c -fobjc-arc -target arm64-apple-macos14.0 helpers/catch.m -o build/catch.o
swiftc -O -swift-version 5 -target arm64-apple-macos14.0 -import-objc-header helpers/catch.h \
  Sources/*.swift build/catch.o -o "$APP/Contents/MacOS/Jarvis"
cp Info.plist "$APP/Contents/Info.plist"
cp -R tools "$APP/Contents/Resources/tools"
cp -R Resources/hud "$APP/Contents/Resources/hud"
cp -R Resources/console "$APP/Contents/Resources/console"
swiftc -O -swift-version 5 -target arm64-apple-macos14.0 helpers/places.swift -o "$APP/Contents/Resources/tools/places"
swiftc -O -swift-version 5 -target arm64-apple-macos14.0 helpers/readscreen.swift -o "$APP/Contents/Resources/tools/readscreen"
# Sign with the stable local identity so macOS remembers permissions across rebuilds.
if security find-identity -p codesigning | grep -q "JARVIS Local Signing"; then
  codesign --force --sign "JARVIS Local Signing" "$APP"
else
  codesign --force --sign - "$APP"
fi
# Install the neural voice server next to its model.
mkdir -p ~/.jarvis/tts && cp tts_server.py ~/.jarvis/tts/
mkdir -p ~/Applications
pkill -x Jarvis 2>/dev/null && sleep 1 || true
rm -rf ~/Applications/JARVIS.app
cp -R "$APP" ~/Applications/JARVIS.app
echo "Built and installed ~/Applications/JARVIS.app"
[[ "$1" == "--run" ]] && open ~/Applications/JARVIS.app
exit 0
