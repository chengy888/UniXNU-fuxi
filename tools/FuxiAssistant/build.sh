#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/../.." && pwd)"
APP="$DIR/UniXNU-Fuxi-Assistant.app"
MACOS="$APP/Contents/MacOS"
RES="$APP/Contents/Resources"

rm -rf "$APP"
mkdir -p "$MACOS" "$RES"

echo "[1/4] Compiling macOS SwiftUI app..."
swiftc -O -parse-as-library \
  -framework SwiftUI -framework AppKit -framework Foundation -framework Security \
  "$DIR/FuxiAssistantApp.swift" \
  -o "$MACOS/UniXNU-Fuxi-Assistant"

echo "[2/4] Compiling native macos_nac_relay..."
if [ -f "$ROOT/drivers/AppleAuthStore/scripts/macos_nac_relay.m" ]; then
  RELAY_SRC="$ROOT/drivers/AppleAuthStore/scripts/macos_nac_relay.m"
else
  RELAY_SRC="$ROOT/UniXNU-fuxi/drivers/AppleAuthStore/scripts/macos_nac_relay.m"
fi
clang -fobjc-arc -O2 -Wall -Wextra -Werror \
  -framework Foundation -framework Security \
  "$RELAY_SRC" -o "$RES/macos_nac_relay"
chmod 0755 "$RES/macos_nac_relay"

echo "[3/5] Generating macOS AppIcon.icns..."
ICONSET="$(mktemp -d)/AppIcon.iconset"
swift "$DIR/generate_icon.swift" "$ICONSET"
iconutil -c icns "$ICONSET" -o "$RES/AppIcon.icns"
rm -rf "$(dirname "$ICONSET")"

echo "[4/5] Bundling usbmux_proxy.py and Info.plist..."
if [ -f "$DIR/usbmux_proxy.py" ]; then
  PROXY_SRC="$DIR/usbmux_proxy.py"
else
  PROXY_SRC="$ROOT/tools/usbmux_proxy.py"
fi
cp "$PROXY_SRC" "$RES/usbmux_proxy.py"
chmod 0755 "$RES/usbmux_proxy.py"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>
  <string>UniXNU Fuxi 助手</string>
  <key>CFBundleDisplayName</key>
  <string>UniXNU Fuxi 助手</string>
  <key>CFBundleIdentifier</key>
  <string>org.unixnu.fuxi.assistant</string>
  <key>CFBundleVersion</key>
  <string>1.0</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0</string>
  <key>CFBundleExecutable</key>
  <string>UniXNU-Fuxi-Assistant</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
PLIST

echo "[5/5] Ad-hoc signing app bundle..."
codesign --force --deep --sign - "$APP"
touch "$APP"
echo "DONE: $APP"
