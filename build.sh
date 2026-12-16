#!/bin/bash
# Builds Optimus and assembles build/Optimus.app.
#   ./build.sh           build the app
#   ./build.sh --open    build, then launch it
#   ./build.sh --install build, then copy it to /Applications
set -euo pipefail
cd "$(dirname "$0")"

APP="build/Optimus.app"

# Use Xcode's toolchain: a swiftly-managed swift on PATH may not match the macOS SDK.
xcrun swift build -c release

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Optimus "$APP/Contents/MacOS/Optimus"
cp Support/Info.plist "$APP/Contents/Info.plist"

if [ ! -f build/AppIcon.icns ]; then
    xcrun swift Support/make-icon.swift build/AppIcon.iconset
    iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns
fi
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

codesign --force --sign - "$APP" >/dev/null 2>&1

echo "Built $APP"

case "${1:-}" in
    --open)
        open "$APP"
        ;;
    --install)
        rm -rf /Applications/Optimus.app
        cp -R "$APP" /Applications/Optimus.app
        echo "Installed /Applications/Optimus.app"
        ;;
esac
