#!/usr/bin/env bash
# Legacy entry point kept for compatibility: delegates to scripts/deploy-web.sh so the
# Streamy Web App is never accidentally overwritten by the old static landing page.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
exec "$ROOT/scripts/deploy-web.sh" "$@"
