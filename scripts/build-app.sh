#!/usr/bin/env bash
# Builds the release binary and assembles build/Streamy.app.
#
# Environment:
#   STREAMY_PERSONAL_BUILD    1 for build/personal/Streamy.app, with full-screen launch and no update feed.
#   STREAMY_SIGNING_IDENTITY  explicit certificate SHA-1 for the bundle; defaults to ad-hoc.
#   STREAMY_WITH_PLAYER       1 to bundle Streamy Player (castLabs ECS Chromium, player-host/) at
#                             Contents/Helpers/Streamy Player.app; off by default (every source uses WebKit).
#   STREAMY_EVS_SIGN          1 for a castLabs EVS production VMP signature on the player (when STREAMY_WITH_PLAYER=1).
#   STREAMY_VMP_PYTHON        python3 with `cryptography` and `macholib`, for the VMP integrity check.
#   STREAMY_PROVISIONING_PROFILE  provisioning profile for com.aditya.streamy with push. When set, it is embedded and the
#                             app is signed with Resources/Streamy.entitlements so "Play On" pushes reach this Mac; it
#                             needs STREAMY_SIGNING_IDENTITY from the same team. Without it, pushes stay off.
#   STREAMY_BUILD_NUMBER      CFBundleVersion; defaults to the build time (yyyymmddHHMM), so every build is newer for
#                             Sparkle updates.
#   STREAMY_HARDENED_RUNTIME  1 to sign both bundles with the hardened runtime and a secure timestamp, as notarization
#                             (sharing the app with other Macs) requires.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

APP_NAME="Streamy"
BUNDLE_ID="com.aditya.streamy"
APP_DIR="$ROOT/build/$APP_NAME.app"
BUILD_NUMBER="${STREAMY_BUILD_NUMBER:-$(date +%Y%m%d%H%M)}"
SHORT_VERSION="$(date +%Y.%-m.%-d)"
if [[ "${STREAMY_PERSONAL_BUILD:-0}" == "1" ]]; then
  APP_DIR="$ROOT/build/personal/$APP_NAME.app"
  DISTRIBUTION_PLIST='
    <key>StreamyPersonalBuild</key>
    <true/>'
else
  # The private half of the update-signing key is in the login keychain (see scripts/release-mac.sh).
  DISTRIBUTION_PLIST='
    <key>SUFeedURL</key>
    <string>https://streamy.adityakinjawadekar.com/appcast.xml</string>
    <key>SUPublicEDKey</key>
    <string>kyd7YeAK3eYxYc3m7fxIoWazclb9R0SM8raCJwBMuqk=</string>
    <key>SUEnableAutomaticChecks</key>
    <true/>'
fi
PLAYER_DIR="$ROOT/player-host"
PLAYER_APP="$PLAYER_DIR/build/app/Streamy Player.app"
VMP_PYTHON="${STREAMY_VMP_PYTHON:-python3}"
WITH_PLAYER=0
[[ "${STREAMY_WITH_PLAYER:-0}" == "1" ]] && WITH_PLAYER=1

if [[ "$WITH_PLAYER" == "1" ]]; then
  [[ -d "$PLAYER_DIR/node_modules/electron/dist/Electron.app" ]] || {
    echo "Streamy Player needs the pinned castLabs ECS release: run 'npm ci' in player-host/ (or set STREAMY_WITHOUT_PLAYER=1)." >&2
    exit 1
  }
  # Skip rebuilding and re-signing the ~300 MB Electron player when player-host inputs and signing flags haven't changed.
  PLAYER_STAMP_FILE="$PLAYER_DIR/build/.stamp"
  PLAYER_STAMP="$(
    {
      printf 'id=%s\nhardened=%s\nevs=%s\n' "${STREAMY_SIGNING_IDENTITY:-}" "${STREAMY_HARDENED_RUNTIME:-0}" "${STREAMY_EVS_SIGN:-0}"
      find "$PLAYER_DIR/src" "$PLAYER_DIR/resources" "$PLAYER_DIR/scripts" "$PLAYER_DIR/package.json" "$PLAYER_DIR/package-lock.json" "$PLAYER_DIR/tsconfig.json" -type f 2>/dev/null \
        | LC_ALL=C sort | xargs shasum -a 256
    } | shasum -a 256 | awk '{print $1}'
  )"
  if [[ "${STREAMY_REBUILD_PLAYER:-0}" == "1" || ! -d "$PLAYER_APP" || "$(cat "$PLAYER_STAMP_FILE" 2>/dev/null || true)" != "$PLAYER_STAMP" ]]; then
    # Builds, VMP-signs (when requested), and code-signs the player inside out, then verifies it.
    STREAMY_VMP_PYTHON="$VMP_PYTHON" "$PLAYER_DIR/scripts/build-app.sh"
    mkdir -p "$(dirname "$PLAYER_STAMP_FILE")"
    printf '%s\n' "$PLAYER_STAMP" > "$PLAYER_STAMP_FILE"
  else
    echo "Reusing cached signed Streamy Player.app (unchanged)."
  fi
fi

swift build -c release

if [[ ! -f "$ROOT/Resources/AppIcon.icns" || "$ROOT/scripts/generate-app-icon.swift" -nt "$ROOT/Resources/AppIcon.icns" ]]; then
  "$ROOT/scripts/generate-app-icon.sh"
fi

BIN_DIR="$(swift build -c release --show-bin-path)"

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$BIN_DIR/$APP_NAME" "$APP_DIR/Contents/MacOS/$APP_NAME"
mkdir -p "$APP_DIR/Contents/Frameworks"
ditto "$BIN_DIR/Sparkle.framework" "$APP_DIR/Contents/Frameworks/Sparkle.framework"
cp "$ROOT/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
cp -R "$ROOT/Resources/ServiceIcons" "$APP_DIR/Contents/Resources/"
cp -R "$ROOT/Resources/SonyLIV" "$APP_DIR/Contents/Resources/"
cp -R "$ROOT/Resources/AdGuard" "$APP_DIR/Contents/Resources/"
if [[ "$WITH_PLAYER" == "1" ]]; then
  # ditto keeps the player's signatures, symlinks, and castLabs .sig files exactly as signed.
  mkdir -p "$APP_DIR/Contents/Helpers"
  ditto "$PLAYER_APP" "$APP_DIR/Contents/Helpers/Streamy Player.app"
fi

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundleDisplayName</key>
    <string>$APP_NAME</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$SHORT_VERSION</string>
    <key>CFBundleVersion</key>
    <string>$BUILD_NUMBER</string>
$DISTRIBUTION_PLIST
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>CFBundleURLTypes</key>
    <array>
      <dict><key>CFBundleURLName</key><string>Web links</string><key>CFBundleURLSchemes</key><array><string>http</string><string>https</string></array></dict>
      <dict><key>CFBundleURLName</key><string>Streamy links</string><key>CFBundleURLSchemes</key><array><string>streamy</string></array></dict>
    </array>
    <key>NSMicrophoneUsageDescription</key>
    <string>Streamy uses your microphone for Watch Party voice calls.</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.entertainment</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrefersDisplaySafeAreaCompatibilityMode</key>
    <false/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
PLIST

printf 'APPL????' > "$APP_DIR/Contents/PkgInfo"

# Sign Streamy itself only. The nested player is already signed inside out after its VMP signing;
# --deep would re-sign the castLabs binaries, which is never needed here and could disturb the VMP setup.
# Sparkle's helpers are signed inside out first, as Sparkle's documentation describes for Developer ID apps.
NOTARIZABLE=()
[[ "${STREAMY_HARDENED_RUNTIME:-0}" == "1" ]] && NOTARIZABLE=(--timestamp --options runtime)
SPARKLE="$APP_DIR/Contents/Frameworks/Sparkle.framework"
SPARKLE_SIGN=(codesign --force ${NOTARIZABLE[@]+"${NOTARIZABLE[@]}"} -s "${STREAMY_SIGNING_IDENTITY:--}")
"${SPARKLE_SIGN[@]}" "$SPARKLE/Versions/B/XPCServices/Installer.xpc"
"${SPARKLE_SIGN[@]}" --preserve-metadata=entitlements "$SPARKLE/Versions/B/XPCServices/Downloader.xpc"
"${SPARKLE_SIGN[@]}" "$SPARKLE/Versions/B/Autoupdate"
"${SPARKLE_SIGN[@]}" "$SPARKLE/Versions/B/Updater.app"
"${SPARKLE_SIGN[@]}" "$SPARKLE"

if [[ -n "${STREAMY_PROVISIONING_PROFILE:-}" ]]; then
  [[ -n "${STREAMY_SIGNING_IDENTITY:-}" ]] || { echo "STREAMY_PROVISIONING_PROFILE needs STREAMY_SIGNING_IDENTITY." >&2; exit 1; }
  cp "$STREAMY_PROVISIONING_PROFILE" "$APP_DIR/Contents/embedded.provisionprofile"
  codesign --force ${NOTARIZABLE[@]+"${NOTARIZABLE[@]}"} --entitlements "$ROOT/Resources/Streamy.entitlements" -s "$STREAMY_SIGNING_IDENTITY" "$APP_DIR"
else
  codesign --force -s "${STREAMY_SIGNING_IDENTITY:--}" "$APP_DIR"
fi
codesign --verify --deep --strict --verbose=2 "$APP_DIR"

if [[ "$WITH_PLAYER" == "1" ]]; then
  if "$VMP_PYTHON" -I -c 'import cryptography, macholib' 2>/dev/null; then
    # Integrity of the embedded player's castLabs VMP signature (not proof of a production certificate).
    "$VMP_PYTHON" -I "$PLAYER_DIR/node_modules/electron/vmp-resign.py" -v -Y -M "Streamy Player.app" "$APP_DIR/Contents/Helpers"
  else
    echo "note: $VMP_PYTHON lacks cryptography+macholib; skipped the embedded player's VMP integrity check (set STREAMY_VMP_PYTHON)"
  fi
fi

echo "Built $APP_DIR"
