#!/usr/bin/env bash
# Builds the display-cover helper used by the full-display presentation window.
set -euo pipefail

HOST="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$HOST/build/native"
mkdir -p "$OUT"
swiftc -O -swift-version 6 -target "$(uname -m)-apple-macos13" \
  "$HOST/native/DisplayCoverProbe.swift" -o "$OUT/streamy-display-cover"
echo "Built $OUT/streamy-display-cover"
