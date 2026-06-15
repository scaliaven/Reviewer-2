#!/usr/bin/env bash
# Build "Reviewer 2.app" — the notch island GUI — from the ControlIsland
# SwiftPM target and install it to /Applications (or ~/Applications if that
# isn't writable). The .app is a thin wrapper: it bundles the release binary
# and marks it an LSUIElement (accessory) app so it has no Dock icon and only
# shows the floating island under the notch.
#
# Usage: zsh scripts/build-island-app.sh   (run from the repo root)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"
APP_NAME="Reviewer 2"

echo "==> Building ControlIsland (release)…"
swift build -c release --product ControlIsland
BIN="$(swift build -c release --show-bin-path)/ControlIsland"

STAGE_ROOT="$(mktemp -d)"
APP="$STAGE_ROOT/$APP_NAME.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
install -m 0755 "$BIN" "$APP/Contents/MacOS/ControlIsland"

cat > "$APP/Contents/Info.plist" <<'PLIST'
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

# --- app icon: render 1024 PNG → iconset → AppIcon.icns ---
ICONSET="$STAGE_ROOT/AppIcon.iconset"
PNG1024="$STAGE_ROOT/icon-1024.png"
mkdir -p "$ICONSET"
swift "$REPO_ROOT/scripts/render-icon.swift" "$PNG1024" >/dev/null
for s in 16 32 128 256 512; do
  sips -z "$s" "$s"             "$PNG1024" --out "$ICONSET/icon_${s}x${s}.png"    >/dev/null
  sips -z "$((s*2))" "$((s*2))" "$PNG1024" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

DEST_DIR="/Applications"
if [ ! -w "$DEST_DIR" ]; then
  DEST_DIR="$HOME/Applications"
  mkdir -p "$DEST_DIR"
fi

rm -rf "$DEST_DIR/$APP_NAME.app"
ditto "$APP" "$DEST_DIR/$APP_NAME.app"
# Ad-hoc sign so it has a stable identity (no Developer ID needed locally).
codesign --force --sign - "$DEST_DIR/$APP_NAME.app" >/dev/null 2>&1 || true
rm -rf "$STAGE_ROOT"

echo "==> Installed: $DEST_DIR/$APP_NAME.app"
echo "    Launch:    open \"$DEST_DIR/$APP_NAME.app\""
echo "    The island hangs under the notch; hover it to expand. Quit via the ✕"
echo "    in the expanded view. It monitors only (never gates your sessions)."
