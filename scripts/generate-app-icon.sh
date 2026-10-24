#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RESOURCE_DIR="$ROOT/Resources"
ICONSET="$RESOURCE_DIR/AppIcon.iconset"
mkdir -p "$RESOURCE_DIR"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"

swift "$ROOT/scripts/generate-app-icon.swift" "$RESOURCE_DIR/AppIcon-source.png"
for size in 16 32 64 128 256 512; do
    sips -z "$size" "$size" "$RESOURCE_DIR/AppIcon-source.png" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -z "$double" "$double" "$RESOURCE_DIR/AppIcon-source.png" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$RESOURCE_DIR/AppIcon.icns"
rm -rf "$ICONSET" "$RESOURCE_DIR/AppIcon-source.png"
