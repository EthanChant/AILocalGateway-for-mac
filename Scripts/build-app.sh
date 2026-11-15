#!/bin/bash
# Builds "dist/Claude Gateway.app": Scripts/build-app.sh
# Needs only the Xcode Command Line Tools (xcode-select --install). The app is signed ad hoc, for this Mac.
set -euo pipefail
cd "$(dirname "$0")/.."

app="dist/Claude Gateway.app"
icon="Resources/AppIcon.icns"

if [[ ! -f "$icon" ]]; then
    echo "Drawing the app icon ..."
    work="$(mktemp -d)"
    swift Scripts/make-icon.swift "$work/icon.png"
    mkdir "$work/AppIcon.iconset"
    for size in 16 32 128 256 512; do
        sips -z $size $size "$work/icon.png" --out "$work/AppIcon.iconset/icon_${size}x${size}.png" > /dev/null
        sips -z $((size * 2)) $((size * 2)) "$work/icon.png" --out "$work/AppIcon.iconset/icon_${size}x${size}@2x.png" > /dev/null
    done
    iconutil -c icns "$work/AppIcon.iconset" -o "$icon"
    rm -rf "$work"
fi

echo "Compiling ..."
# A build folder of its own, so release builds and `swift test` don't disturb each other's build state.
scratch=".build/app"
Scripts/swiftpm.sh build -c release --product ClaudeGateway --scratch-path "$scratch"
binary="$(Scripts/swiftpm.sh build -c release --scratch-path "$scratch" --show-bin-path)/ClaudeGateway"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$binary" "$app/Contents/MacOS/ClaudeGateway"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp "$icon" "$app/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$app"

echo "Built: $app ($(du -sh "$app" | cut -f1 | tr -d ' '))"
