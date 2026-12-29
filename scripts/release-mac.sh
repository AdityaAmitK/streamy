#!/usr/bin/env bash
# Publishes a Mac release that friends can download and that installed copies update to through Sparkle.
#
# Builds the signed app with the hardened runtime, notarizes and staples it, packs a notarized Streamy.dmg, adds it to
# the Sparkle feed (signed with the update key in the login keychain, account "streamy"), and uploads both to
# https://streamy.adityakinjawadekar.com on the owner's VPS. Installed copies, this Mac's included, pick it up
# through Streamy → Check for Updates… or the daily check.
#
# Needs: STREAMY_SIGNING_IDENTITY, STREAMY_PROVISIONING_PROFILE, notarytool keychain profile,
# and STREAMY_VPS + STREAMY_VPS_KEY for SSH upload.
set -euo pipefail

if [[ "${STREAMY_PERSONAL_BUILD:-0}" == "1" ]]; then
  echo "Personal Streamy builds are local only. Use scripts/build-app.sh." >&2
  exit 1
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

IDENTITY="${STREAMY_SIGNING_IDENTITY:?Set STREAMY_SIGNING_IDENTITY to your Developer ID Application SHA-1 or name}"
PROFILE="${STREAMY_PROVISIONING_PROFILE:-$HOME/.config/streamy/Streamy_DeveloperID.provisionprofile}"
NOTARY_PROFILE="${STREAMY_NOTARY_PROFILE:-streamy-notary}"
VPS="${STREAMY_VPS:?Set STREAMY_VPS (e.g. root@your-server)}"
VPS_KEY="${STREAMY_VPS_KEY:?Set STREAMY_VPS_KEY to your SSH private key path}"
VPS_DIR="${STREAMY_VPS_DIR:-/var/www/streamy}"
SITE="${STREAMY_SITE:-https://streamy.adityakinjawadekar.com}"
RELEASES="$ROOT/build/releases"
SPARKLE_BIN="$ROOT/.build/artifacts/sparkle/Sparkle/bin"

STREAMY_HARDENED_RUNTIME=1 \
  STREAMY_SIGNING_IDENTITY="$IDENTITY" STREAMY_PROVISIONING_PROFILE="$PROFILE" \
  bash scripts/build-app.sh

APP="$ROOT/build/Streamy.app"
BUILD_NUMBER="$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$APP/Contents/Info.plist")"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Single-pass notarization: Apple notarizes Streamy.app inside the signed DMG in one submission,
# avoiding a redundant ~141 MB Streamy.zip upload and wait.
echo "Packing and notarizing the disk image…"
mkdir -p "$RELEASES"
DMG="$RELEASES/Streamy-$BUILD_NUMBER.dmg"
# The disk image opens to Streamy beside an Applications shortcut, so installing is one drag.
STAGE="$WORK/dmg"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/Streamy.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname Streamy -srcfolder "$STAGE" -ov -format UDRW "$WORK/rw.dmg" -quiet
MOUNT="$(hdiutil attach "$WORK/rw.dmg" -nobrowse -noautoopen | awk -F'\t' '/\/Volumes\// { print $NF }')"
osascript <<APPLESCRIPT || echo "note: couldn't arrange the disk image window; it still has the Applications shortcut"
tell application "Finder"
  tell disk (do shell script "basename " & quoted form of "$MOUNT")
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set bounds of container window to {200, 120, 760, 460}
    set viewOptions to icon view options of container window
    set arrangement of viewOptions to not arranged
    set icon size of viewOptions to 128
    set position of item "Streamy.app" of container window to {140, 160}
    set position of item "Applications" of container window to {420, 160}
    update without registering applications
    close
  end tell
end tell
APPLESCRIPT
sync
hdiutil detach "$MOUNT" -quiet
# Fast zlib compression (level 1) builds the DMG much faster while staying compact for upload.
hdiutil convert "$WORK/rw.dmg" -format UDZO -imagekey zlib-level=1 -o "$DMG" -ov -quiet
codesign --timestamp -s "$IDENTITY" "$DMG"
xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$DMG"
spctl -a -t open --context context:primary-signature "$DMG"

echo "Updating the feed (with binary deltas)…"
# Stage the current DMG plus up to 2 previous DMGs so generate_appcast produces small binary .delta patches
# (typically a few MB instead of the full ~141 MB DMG), while keeping only the latest item in appcast.xml.
FEED="$WORK/feed"
mkdir -p "$FEED"
while IFS= read -r prev; do
  cp -c "$prev" "$FEED/" 2>/dev/null || cp "$prev" "$FEED/"
done < <(ls -1t "$RELEASES"/Streamy-*.dmg 2>/dev/null | head -n 3)
ssh -i "$VPS_KEY" -o BatchMode=yes "$VPS" "cat $VPS_DIR/appcast.xml 2>/dev/null || true" > "$FEED/appcast.xml"
[[ -s "$FEED/appcast.xml" ]] || rm "$FEED/appcast.xml"
"$SPARKLE_BIN/generate_appcast" --account streamy --download-url-prefix "$SITE/" --maximum-versions 1 --maximum-deltas 2 "$FEED"

echo "Uploading…"
shopt -s nullglob
DELTAS=("$FEED"/*.delta)
shopt -u nullglob
scp -i "$VPS_KEY" -q "$FEED/Streamy-$BUILD_NUMBER.dmg" ${DELTAS[@]+"${DELTAS[@]}"} "$VPS:$VPS_DIR/"
scp -i "$VPS_KEY" -q "$FEED/appcast.xml" "$VPS:$VPS_DIR/appcast.xml"
KEEP_DELTAS=""
for d in ${DELTAS[@]+"${DELTAS[@]}"}; do
  KEEP_DELTAS+=" ! -name '$(basename "$d")'"
done
ssh -i "$VPS_KEY" -o BatchMode=yes "$VPS" \
  "ln -sfn 'Streamy-$BUILD_NUMBER.dmg' '$VPS_DIR/Streamy.dmg' && ls -1t '$VPS_DIR'/Streamy-*.dmg 2>/dev/null | tail -n +3 | xargs -r rm -f && find '$VPS_DIR' -maxdepth 1 -type f -name '*.delta' $KEEP_DELTAS -delete"

# This Mac updates through Sparkle like any other: macOS's App Management protection refuses to let Terminal overwrite
# the notarized app in /Applications.

echo "Released Streamy $BUILD_NUMBER: $SITE/Streamy.dmg"
