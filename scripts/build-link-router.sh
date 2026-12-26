#!/usr/bin/env bash
# Optional for Crest users. Launch Streamy once to publish its sites, then
# select Streamy Links under System Settings > Desktop & Dock > Default web browser.
set -euo pipefail
cd "$(dirname "$0")/.."
app="build/Streamy Links.app"
mkdir -p "$app/Contents/MacOS"
swiftc -swift-version 6 -O Sources/StreamyLinks/main.swift -o "$app/Contents/MacOS/StreamyLinks"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
    <key>CFBundleName</key><string>Streamy Links</string>
    <key>CFBundleIdentifier</key><string>com.aditya.streamy.links</string>
    <key>CFBundleExecutable</key><string>StreamyLinks</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSUIElement</key><true/>
    <key>CFBundleURLTypes</key><array><dict>
        <key>CFBundleTypeRole</key><string>Viewer</string>
        <key>CFBundleURLSchemes</key><array><string>http</string><string>https</string></array>
    </dict></array>
    <key>CFBundleDocumentTypes</key><array><dict>
        <key>CFBundleTypeRole</key><string>Viewer</string>
        <key>LSItemContentTypes</key><array><string>public.html</string></array>
        <key>LSHandlerRank</key><string>Alternate</string>
    </dict></array>
</dict></plist>
PLIST
codesign --force --options runtime -s "${STREAMY_SIGNING_IDENTITY:--}" "$app"
codesign --verify --strict "$app"
