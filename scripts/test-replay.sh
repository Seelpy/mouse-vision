#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mode=()
if [[ "${1:-}" = --ui ]]; then mode=(--ui); shift; fi
swift build "$@" -c debug --target GazeCore
bin=$(swift build "$@" -c debug --show-bin-path)
swiftc -package-name mouse_vision -target "$(uname -m)-apple-macosx14.0" \
    -I "$bin" -I "$bin/Modules" -Xcc -DACCELERATE_NEW_LAPACK \
    Sources/MouseVision/{Camera,Recording,Canvas,Desktop}.swift Tests/MouseReplayTests/main.swift \
    "$bin"/GazeCore.build/*.swift.o -o "$bin/MouseReplayTests"
if [[ ${#mode[@]} -gt 0 ]]; then "$bin/MouseReplayTests" --ui; else "$bin/MouseReplayTests"; fi
