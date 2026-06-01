#!/bin/bash
# Build the iMessage Exporter and package it as a real macOS .app bundle.
#
# Usage:
#   ./build.sh          # build release + open the app
#   ./build.sh debug    # build debug (faster compile)
#   ./build.sh run      # build + `swift run` (no .app bundle)

set -euo pipefail
cd "$(dirname "$0")"

MODE="${1:-release}"
APP_NAME="iMessageExporter"
APP_BUNDLE="$APP_NAME.app"

if [[ "$MODE" == "run" ]]; then
    echo "→ swift run (development mode)"
    exec swift run -c release "$APP_NAME"
fi

CONFIG="release"
[[ "$MODE" == "debug" ]] && CONFIG="debug"

echo "→ Building ($CONFIG)..."
swift build -c "$CONFIG"

BIN=".build/$CONFIG/$APP_NAME"
if [[ ! -x "$BIN" ]]; then
    echo "✗ Build did not produce $BIN" >&2
    exit 1
fi

echo "→ Packaging $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"
cp "$BIN" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"

cat > "$APP_BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundleIdentifier</key>
    <string>local.imessage.exporter</string>
    <key>CFBundleName</key>
    <string>iMessage Exporter</string>
    <key>CFBundleDisplayName</key>
    <string>iMessage Exporter</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.utilities</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSContactsUsageDescription</key>
    <string>Used to resolve phone numbers and email addresses to contact names.</string>
</dict>
</plist>
EOF

# Ad-hoc sign so macOS will launch it without quarantine issues.
codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null 2>&1 || true

echo "✓ Built $APP_BUNDLE"
echo ""
echo "IMPORTANT: grant Full Disk Access to the app before launching."
echo "    System Settings → Privacy & Security → Full Disk Access → +"
echo "    → select $(pwd)/$APP_BUNDLE"
echo ""
echo "Opening the app..."
open "$APP_BUNDLE"
