#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app="$PWD/dist/Mouse Vision.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" .build/Vision.iconset
swift build "$@" -c release --product MouseVision
bin=$(swift build "$@" -c release --show-bin-path)
cp "$bin/MouseVision" "$app/Contents/MacOS/MouseVision"
cp Resources/Info.plist "$app/Contents/Info.plist"
swiftc scripts/icon.swift -o .build/MakeIcon
.build/MakeIcon "$app/Contents/Resources/Vision.icns"
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
printf 'Ready: %s\n' "$app"
