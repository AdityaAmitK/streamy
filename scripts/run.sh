#!/usr/bin/env bash
# Builds Streamy.app and opens it.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

"$ROOT/scripts/build-app.sh"
open "$ROOT/build/Streamy.app"
