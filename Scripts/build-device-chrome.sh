#!/bin/bash
# Build the /remote device shells from the Device Hub chrome bundles in Xcode.
# The rendered PNGs stay out of git: they are Apple artwork, not source.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/LoopCtrlApp/Resources/DeviceChrome"
SRC="/Library/Developer/DeviceKit/Chrome"

mkdir -p "$OUT"
if [ ! -d "$SRC" ]; then
    echo "⚠️  Device Hub chrome not found at $SRC; /remote will use the CSS shell."
    exit 0
fi

swift "$ROOT/Scripts/render-device-chrome.swift" "$OUT"
