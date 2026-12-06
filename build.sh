#!/bin/bash
# Builds MacXplorer.app into ./build. Usage: ./build.sh [--install] [--dmg]
#   --install  copies it to ~/Applications
#   --dmg      also makes build/MacXplorer-<version>.dmg (drag-to-Applications installer)
set -euo pipefail
cd "$(dirname "$0")"

SDKROOT="${SDKROOT:-/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk}" swift build -c release

APP="build/MacXplorer.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/MacXplorer "$APP/Contents/MacOS/MacXplorer"
cp Resources/Info.plist "$APP/Contents/Info.plist"
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"
# Hardened runtime stops other programs injecting code into the app (and borrowing its Full Disk Access).
codesign --force --options runtime --entitlements Resources/MacXplorer.entitlements --sign - "$APP" >/dev/null

echo "Built $APP"
for arg in "$@"; do
    case "$arg" in
    --install)
        mkdir -p "$HOME/Applications"
        rm -rf "$HOME/Applications/MacXplorer.app"
        cp -R "$APP" "$HOME/Applications/"
        echo "Installed to ~/Applications/MacXplorer.app"
        ;;
    --dmg)
        VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Resources/Info.plist)
        DMG="build/MacXplorer-$VERSION.dmg"
        STAGE=$(mktemp -d)
        cp -R "$APP" "$STAGE/"
        ln -s /Applications "$STAGE/Applications"
        rm -f "$DMG"
        hdiutil create -volname "MacXplorer" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
        rm -rf "$STAGE"
        echo "Built $DMG"
        ;;
    esac
done
