#!/usr/bin/env bash
# Builds Streamy.app and opens it.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

"$ROOT/scripts/build-app.sh"
if [[ "${STREAMY_PERSONAL_BUILD:-0}" == "1" ]]; then
  open "$ROOT/build/personal/Streamy.app"
else
  open "$ROOT/build/Streamy.app"
fi
