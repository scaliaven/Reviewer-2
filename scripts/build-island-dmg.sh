#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Reviewer 2"
DMG_NAME="Reviewer-2-macOS"
OUT_DIR="$REPO_ROOT/dist"
STAGE_ROOT="$(mktemp -d)"
APP_DIR="$STAGE_ROOT/$APP_NAME.app"

cleanup() {
  rm -rf "$STAGE_ROOT"
}
trap cleanup EXIT

cd "$REPO_ROOT"

echo "==> Building ControlIsland (release)"
swift build -c release --product ControlIsland
BIN="$(swift build -c release --show-bin-path)/ControlIsland"

echo "==> Assembling app bundle"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
install -m 0755 "$BIN" "$APP_DIR/Contents/MacOS/ControlIsland"

cat > "$APP_DIR/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Reviewer 2</string>
    <key>CFBundleDisplayName</key><string>Reviewer 2</string>
    <key>CFBundleIdentifier</key><string>com.reviewer2.island</string>
    <key>CFBundleExecutable</key><string>ControlIsland</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

ICONSET="$STAGE_ROOT/AppIcon.iconset"
PNG1024="$STAGE_ROOT/icon-1024.png"
mkdir -p "$ICONSET"
swift "$REPO_ROOT/scripts/render-icon.swift" "$PNG1024" >/dev/null
for s in 16 32 128 256 512; do
  sips -z "$s" "$s" "$PNG1024" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z "$((s*2))" "$((s*2))" "$PNG1024" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP_DIR/Contents/Resources/AppIcon.icns"

codesign --force --sign - "$APP_DIR" >/dev/null 2>&1 || true

mkdir -p "$OUT_DIR"
DMG_PATH="$OUT_DIR/$DMG_NAME.dmg"
rm -f "$DMG_PATH"

echo "==> Creating DMG"
hdiutil create -volname "$APP_NAME" -srcfolder "$APP_DIR" -ov -format UDZO "$DMG_PATH" >/dev/null

echo "==> DMG ready: $DMG_PATH"
