#!/usr/bin/env bash
# Builds the Streamy Web App in web/ and deploys web/dist/ to https://streamy.adityakinjawadekar.com
# on the owner's VPS (/var/www/streamy), leaving Mac downloads (Streamy*.dmg, *.delta, appcast.xml) untouched.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VPS="${STREAMY_VPS:?Set STREAMY_VPS (e.g. root@your-server)}"
VPS_KEY="${STREAMY_VPS_KEY:?Set STREAMY_VPS_KEY to your SSH private key path}"
VPS_DIR="${STREAMY_VPS_DIR:-/var/www/streamy}"

cd "$ROOT/web"
npm ci --no-audit --no-fund
npm run build

# Upload SPA build and clean stale hashed assets while preserving Mac release binaries and Sparkle appcast.
rsync -avz --delete \
  --exclude='Streamy*.dmg' \
  --exclude='Streamy*.exe' \
  --exclude='windows-latest.json' \
  --exclude='*.delta' \
  --exclude='appcast.xml' \
  -e "ssh -i $VPS_KEY -o BatchMode=yes" \
  "$ROOT/web/dist/" "$VPS:$VPS_DIR/"

ssh -i "$VPS_KEY" -o BatchMode=yes "$VPS" "chmod -R a+rX $VPS_DIR"

echo "Deployed Streamy Web App to https://streamy.adityakinjawadekar.com/"
