#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="ContextSyncOSS"
EXEC_TARGET="ContextSyncApp"
APP_DIR="$ROOT_DIR/dist/$APP_NAME.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RES_DIR="$CONTENTS_DIR/Resources"
BIN_PATH="$ROOT_DIR/.build/release/$EXEC_TARGET"

if [[ ! -x "$BIN_PATH" ]]; then
  echo "Release binary not found at $BIN_PATH. Run 'swift build -c release' first." >&2
  exit 1
fi

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"

cp "$ROOT_DIR/assets/ContextSyncLogo.svg" "$RES_DIR/"
cp "$ROOT_DIR/assets/ContextSyncTemplate.svg" "$RES_DIR/"

if [[ -d "$ROOT_DIR/.build/release/ContextSyncOSS_ContextSyncApp.bundle" ]]; then
  cp -R "$ROOT_DIR/.build/release/ContextSyncOSS_ContextSyncApp.bundle" "$RES_DIR/"
fi

ICON_SVG="$ROOT_DIR/assets/ContextSyncLogo.svg"
TMP_ICON_DIR="$(mktemp -d "${TMPDIR:-/tmp}/contextsync-oss-icon.XXXXXX")"
trap 'rm -rf "$TMP_ICON_DIR"' EXIT

RENDERER="$TMP_ICON_DIR/render-icon"
ICON_OK=0
if swiftc -O "$ROOT_DIR/scripts/render-icon.swift" -o "$RENDERER" >/dev/null 2>&1; then
  ICONSET="$TMP_ICON_DIR/AppIcon.iconset"
  mkdir -p "$ICONSET"
  ICON_OK=1
  for size in 16 32 128 256 512; do
    double=$((size * 2))
    "$RENDERER" "$ICON_SVG" "$ICONSET/icon_${size}x${size}.png" "$size" || ICON_OK=0
    "$RENDERER" "$ICON_SVG" "$ICONSET/icon_${size}x${size}@2x.png" "$double" || ICON_OK=0
  done
else
  echo "warning: failed to compile icon renderer; app will ship without AppIcon.icns" >&2
fi

if [[ "$ICON_OK" == 1 ]]; then
  if ! iconutil -c icns "$ICONSET" -o "$RES_DIR/AppIcon.icns" 2>/dev/null; then
    python3 - "$ICONSET" "$RES_DIR/AppIcon.icns" <<'PY'
import os, struct, sys
iconset, out_path = sys.argv[1], sys.argv[2]
mapping = [
    (b"icp4", "icon_16x16.png"),
    (b"ic11", "icon_16x16@2x.png"),
    (b"icp5", "icon_32x32.png"),
    (b"ic12", "icon_32x32@2x.png"),
    (b"ic07", "icon_128x128.png"),
    (b"ic13", "icon_128x128@2x.png"),
    (b"ic08", "icon_256x256.png"),
    (b"ic14", "icon_256x256@2x.png"),
    (b"ic09", "icon_512x512.png"),
    (b"ic10", "icon_512x512@2x.png"),
]
chunks = bytearray()
for fourcc, filename in mapping:
    with open(os.path.join(iconset, filename), "rb") as f:
        data = f.read()
    chunks += fourcc + struct.pack(">I", 8 + len(data)) + data
with open(out_path, "wb") as f:
    f.write(b"icns" + struct.pack(">I", 8 + len(chunks)) + chunks)
PY
  fi
fi

printf 'APPL????' > "$CONTENTS_DIR/PkgInfo"

cat > "$CONTENTS_DIR/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleDisplayName</key>
  <string>ContextSync OSS</string>
  <key>CFBundleExecutable</key>
  <string>ContextSyncOSS</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>dev.contextsync.oss</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>ContextSyncOSS</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"
echo "Built $APP_DIR"
