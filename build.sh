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
# The same certificate each time makes macOS see an update as the same app, so Full Disk Access stays on.
CERT="MacXplorer Signing"
if ! security find-identity -p codesigning | grep "\"$CERT\"" >/dev/null; then
    echo "No \"$CERT\" certificate found: signing without one, so users must allow Full Disk Access again (see README)."
    CERT="-"
fi
codesign --force --options runtime --entitlements Resources/MacXplorer.entitlements --sign "$CERT" "$APP" >/dev/null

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
