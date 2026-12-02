#!/usr/bin/env bash
# Builds the Streamy Web App in web/ and deploys web/dist/ to https://streamy.adityakinjawadekar.com
# on the owner's VPS (/var/www/streamy), preserving Mac downloads (Streamy*.dmg, *.delta, appcast.xml).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VPS="root@187.127.129.8"
VPS_KEY="$HOME/hostinger_vps"
VPS_DIR="/var/www/streamy"

cd "$ROOT/web"
npm ci --no-audit --no-fund
npm run build

# Copy built SPA files without deleting Mac release binaries or Sparkle appcast.
rsync -avz \
  --exclude='Streamy*.dmg' \
  --exclude='*.delta' \
  --exclude='appcast.xml' \
  -e "ssh -i $VPS_KEY -o BatchMode=yes" \
  "$ROOT/web/dist/" "$VPS:$VPS_DIR/"

ssh -i "$VPS_KEY" -o BatchMode=yes "$VPS" "chmod -R a+rX $VPS_DIR"

echo "Deployed Streamy Web App to https://streamy.adityakinjawadekar.com/"
