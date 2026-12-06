#!/bin/bash
# Builds Macmap.app into ./build. Usage: ./build.sh [--install] [--dmg]
#   --install  copies it to ~/Applications
#   --dmg      also makes build/Macmap-<version>.dmg (drag-to-Applications installer)
set -euo pipefail
cd "$(dirname "$0")"

SDKROOT="${SDKROOT:-/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk}" swift build -c release

APP="build/Macmap.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Macmap "$APP/Contents/MacOS/Macmap"
cp Resources/Info.plist "$APP/Contents/Info.plist"
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"
codesign --force --sign - "$APP" >/dev/null

echo "Built $APP"
for arg in "$@"; do
    case "$arg" in
    --install)
        mkdir -p "$HOME/Applications"
        rm -rf "$HOME/Applications/Macmap.app"
        cp -R "$APP" "$HOME/Applications/"
        echo "Installed to ~/Applications/Macmap.app"
        ;;
    --dmg)
        VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Resources/Info.plist)
        DMG="build/Macmap-$VERSION.dmg"
        STAGE=$(mktemp -d)
        cp -R "$APP" "$STAGE/"
        ln -s /Applications "$STAGE/Applications"
        rm -f "$DMG"
        hdiutil create -volname "Macmap" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
        rm -rf "$STAGE"
        echo "Built $DMG"
        ;;
    esac
done
