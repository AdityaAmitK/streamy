#!/usr/bin/env bash
# Uploads the landing page in site/ to https://streamy.adityakinjawadekar.com on the owner's VPS.
#
# /var/www/streamy also holds the Mac releases (Streamy.dmg, Streamy-<build>.dmg) and the Sparkle feed (appcast.xml),
# published by scripts/release-mac.sh. This only adds or replaces the site's own files and never deletes anything.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VPS="root@187.127.129.8"
VPS_KEY="$HOME/hostinger_vps"
VPS_DIR="/var/www/streamy"

cd "$ROOT/site"
ssh -i "$VPS_KEY" -o BatchMode=yes "$VPS" "mkdir -p $VPS_DIR/assets"
scp -i "$VPS_KEY" -q index.html styles.css "$VPS:$VPS_DIR/"
scp -i "$VPS_KEY" -q assets/* "$VPS:$VPS_DIR/assets/"
ssh -i "$VPS_KEY" -o BatchMode=yes "$VPS" "chmod -R a+rX $VPS_DIR/index.html $VPS_DIR/styles.css $VPS_DIR/assets"

echo "Deployed https://streamy.adityakinjawadekar.com/"
