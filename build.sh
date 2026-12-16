#!/bin/bash
# Builds SoloHost.app into ./build. Pass --install to copy it to ~/Applications.
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release
BIN="$(swift build -c release --show-bin-path)/SoloHost"

APP=build/SoloHost.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN" "$APP/Contents/MacOS/SoloHost"
cp Resources/Info.plist "$APP/Contents/Info.plist"
# Ad-hoc signature with a fixed requirement, so macOS keeps the microphone
# permission across rebuilds instead of asking again each time.
codesign --force --sign - --identifier local.solohost \
    -r='designated => identifier "local.solohost"' "$APP"
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
    mkdir -p ~/Applications
    rm -rf ~/Applications/SoloHost.app
    cp -R "$APP" ~/Applications/
    echo "Installed ~/Applications/SoloHost.app"
fi
