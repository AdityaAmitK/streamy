#!/usr/bin/env bash
# Assembles player-host/build/Streamy Player.app from the pinned castLabs ECS distribution.
# It never installs anything, never writes outside player-host/build, and never touches the Swift
# app (/Applications/Streamy.app, com.aditya.streamy) or its data.
#
# Environment:
#   STREAMY_SIGNING_IDENTITY  codesign identity (certificate SHA-1 or name); defaults to ad-hoc "-".
#   STREAMY_HARDENED_RUNTIME  1 to sign with the hardened runtime and resources/entitlements.plist.
#   STREAMY_EVS_SIGN          1 to request castLabs EVS production VMP signing (streaming licenses).
#                             Requires `python3 -m pip install --upgrade castlabs-evs` and an EVS account
#                             the owner created with `python3 -m castlabs_evs.account signup`.
#                             Without it the build keeps castLabs' development VMP signature.
#   STREAMY_VMP_PYTHON        python3 with `cryptography` and `macholib` for the VMP integrity check.
# Streamy's scripts/build-app.sh runs this script and embeds the result in Streamy.app.
set -euo pipefail

HOST="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(cd "$HOST/.." && pwd)"
cd "$HOST"

APP_NAME="Streamy Player"
BUNDLE_ID="com.aditya.streamy.player"
OUT="$HOST/build/app"
APP="$OUT/$APP_NAME.app"
ECS="$HOST/node_modules/electron"
DIST="$ECS/dist/Electron.app"
PLIST="$APP/Contents/Info.plist"
IDENTITY="${STREAMY_SIGNING_IDENTITY:--}"
VMP_PYTHON="${STREAMY_VMP_PYTHON:-python3}"

# 1. The installed ECS must be exactly the pinned release.
PINNED="$(node -p "require('./package.json').devDependencies.electron.split('#v')[1]")"
INSTALLED="$(node -p "require('$ECS/package.json').version")"
[[ -d "$DIST" ]] || { echo "ECS binary missing; run: npm ci" >&2; exit 1; }
[[ "$INSTALLED" == "$PINNED" && "$(cat "$ECS/dist/version")" == "$PINNED" ]] || {
  echo "ECS mismatch: pinned $PINNED, package $INSTALLED, binary $(cat "$ECS/dist/version")" >&2; exit 1; }

# 2. Compile the host and its native helper.
npx --no-install tsc -p tsconfig.json
"$HOST/scripts/build-native.sh"

# 3. Assemble. The main executable and helper names stay "Electron", so Chromium finds its helpers
#    and the castLabs VMP signature files keep matching the binaries they sign.
rm -rf "$APP"
mkdir -p "$OUT"
ditto "$DIST" "$APP"
rm -f "$APP/Contents/Resources/default_app.asar"
RES="$APP/Contents/Resources/app"
mkdir -p "$RES/vendor"
cp -R "$HOST/dist" "$RES/dist"
node -e '
  const p = require(process.argv[1]);
  process.stdout.write(JSON.stringify({ name: p.name, productName: p.productName, version: p.version, main: p.main, private: true }, null, 2) + "\n");
' "$HOST/package.json" > "$RES/package.json"
cp -R "$REPO/Resources/SonyLIV" "$RES/vendor/SonyLIV"
cp -R "$REPO/Resources/AdGuard" "$RES/vendor/AdGuard"
cp "$HOST/build/native/streamy-display-cover" "$APP/Contents/MacOS/streamy-display-cover"
cp "$REPO/Resources/AppIcon.icns" "$APP/Contents/Resources/electron.icns"

VERSION="$(node -p "require('./package.json').version")"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleName $APP_NAME" "$PLIST"
/usr/libexec/PlistBuddy -c "Delete :CFBundleDisplayName" "$PLIST" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :CFBundleDisplayName string $APP_NAME" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$PLIST"
/usr/libexec/PlistBuddy -c "Delete :LSApplicationCategoryType" "$PLIST" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :LSApplicationCategoryType string public.app-category.entertainment" "$PLIST"
# Same as the Swift app: no compatibility letterboxing below the camera housing.
/usr/libexec/PlistBuddy -c "Delete :NSPrefersDisplaySafeAreaCompatibilityMode" "$PLIST" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :NSPrefersDisplaySafeAreaCompatibilityMode bool false" "$PLIST"
xattr -cr "$APP"

# 4. VMP. On macOS it must happen BEFORE code signing (castLabs wiki: VMP, EVS).
VMP="development (castLabs prebuilt ECS $PINNED signature; production license servers generally reject it)"
if [[ "${STREAMY_EVS_SIGN:-0}" == "1" ]]; then
  "$VMP_PYTHON" -m castlabs_evs.vmp sign-pkg "$OUT"
  VMP="castLabs EVS production signature, streaming licenses ($(date -u +%Y-%m-%dT%H:%M:%SZ))"
fi
if "$VMP_PYTHON" -I -c 'import cryptography, macholib' 2>/dev/null; then
  # Checks signature integrity only, not whether the certificate is a production VMP certificate.
  "$VMP_PYTHON" -I "$ECS/vmp-resign.py" -v -Y -M "$APP_NAME.app" "$OUT"
else
  echo "note: $VMP_PYTHON lacks cryptography+macholib; skipped vmp-resign.py -Y integrity check (set STREAMY_VMP_PYTHON)"
fi

CODESIGN_LABEL="ad-hoc"
[[ "$IDENTITY" != "-" ]] && CODESIGN_LABEL="identity $IDENTITY"
[[ "${STREAMY_HARDENED_RUNTIME:-0}" == "1" ]] && CODESIGN_LABEL="$CODESIGN_LABEL, hardened runtime"
node -e '
  const [ecs, vmp, codesign] = process.argv.slice(1);
  process.stdout.write(JSON.stringify({ ecs, vmp, codesign, built: new Date().toISOString() }, null, 2) + "\n");
' "$PINNED" "$VMP" "$CODESIGN_LABEL" > "$RES/build-info.json"

# 5. Code signing, inside out: loose Mach-O files, then nested bundles (deepest first), then the app.
SIGN=(codesign --force --sign "$IDENTITY" --timestamp=none)
if [[ "${STREAMY_HARDENED_RUNTIME:-0}" == "1" ]]; then
  # Notarization also needs Apple's secure timestamp on every signature.
  SIGN=(codesign --force --sign "$IDENTITY" --timestamp --options runtime --entitlements "$HOST/resources/entitlements.plist")
fi
while IFS= read -r -d '' file; do
  if file -b "$file" | grep -q 'Mach-O'; then "${SIGN[@]}" "$file"; fi
done < <(find "$APP/Contents" -type f \( -perm -u+x -o -name '*.dylib' -o -name '*.so' \) \
  -not -path '*/_CodeSignature/*' -not -path "$APP/Contents/MacOS/Electron" -print0)
while IFS= read -r bundle; do
  "${SIGN[@]}" "$bundle"
done < <(find "$APP/Contents" -type d \( -name '*.app' -o -name '*.framework' \) | awk '{ print gsub("/", "/"), $0 }' | sort -rn | cut -d' ' -f2-)
"${SIGN[@]}" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

echo "Built $APP"
echo "VMP: $VMP"
echo "Not installed. Streamy's scripts/build-app.sh embeds this bundle; see docs/playback-engine-plan.md."
