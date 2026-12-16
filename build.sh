#!/bin/bash
# Builds SoloHost.app into ./build.
#   --install  also copies it to ~/Applications
#   --release  also packages it as build/SoloHost-<version>.zip
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release
BIN="$(swift build -c release --show-bin-path)/SoloHost"

APP=build/SoloHost.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/SoloHost"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# Ad-hoc signature with a fixed requirement, so macOS keeps the microphone
# permission across rebuilds instead of asking again each time.
codesign --force --sign - --identifier local.solohost \
    -r='designated => identifier "local.solohost"' "$APP"
echo "Built $APP"

for arg in "$@"; do
    case "$arg" in
        --install)
            mkdir -p ~/Applications
            rm -rf ~/Applications/SoloHost.app
            cp -R "$APP" ~/Applications/
            echo "Installed ~/Applications/SoloHost.app"
            ;;
        --release)
            VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Resources/Info.plist)
            ZIP="build/SoloHost-$VERSION.zip"
            rm -f "$ZIP"
            # ditto keeps the code signature and bundle structure intact.
            ditto -c -k --keepParent "$APP" "$ZIP"
            echo "Packaged $ZIP"
            ;;
    esac
done
