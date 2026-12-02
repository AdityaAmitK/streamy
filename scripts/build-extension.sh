#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EXT_DIR="$ROOT/extension"
OUT_ZIP="$ROOT/web/public/streamy-extension.zip"

mkdir -p "$(dirname "$OUT_ZIP")"
rm -f "$OUT_ZIP"
(cd "$EXT_DIR" && zip -qr "$OUT_ZIP" manifest.json background.js bridge-streamy.js content-player.js netflix-seek.js icon128.png)
echo "Built $OUT_ZIP ($(du -h "$OUT_ZIP" | cut -f1))"
