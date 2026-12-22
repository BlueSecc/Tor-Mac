#!/usr/bin/env bash
# Build "BLUESECC Tor Map.app" with the Command Line Tools (no Xcode project needed).
set -euo pipefail
cd "$(dirname "$0")"
APP="build/BLUESECC Tor Map.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "[*] compiling…"
swiftc -O -swift-version 5 -parse-as-library \
  -target "$(uname -m)-apple-macos14.0" \
  -o "$APP/Contents/MacOS/BluesecTorMap" Sources/*.swift

echo "[*] code editor (Monaco + Emmet)…"
scripts/fetch-editor.sh
EDITOR_DIR="$APP/Contents/Resources/editor"
mkdir -p "$EDITOR_DIR/licenses"
cp Resources/editor/index.html Resources/editor/bluesecc-editor.js Resources/editor/bluesecc-editor.css "$EDITOR_DIR/"
cp -R vendor/monaco/vs "$EDITOR_DIR/vs"
cp vendor/emmet/emmet-monaco.min.js "$EDITOR_DIR/"
cp vendor/monaco/LICENSE "$EDITOR_DIR/licenses/monaco-editor-LICENSE.txt"
cp vendor/monaco/ThirdPartyNotices.txt "$EDITOR_DIR/licenses/monaco-editor-ThirdPartyNotices.txt"
cp vendor/emmet/LICENSE "$EDITOR_DIR/licenses/emmet-monaco-es-LICENSE.txt"

echo "[*] icon…"
ICONSET=build/AppIcon.iconset
rm -rf "$ICONSET"; mkdir -p "$ICONSET"
swift scripts/make_icon.swift build/icon_1024.png
for s in 16 32 128 256 512; do
  sips -z $s $s build/icon_1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) build/icon_1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>BLUESECC Tor Map</string>
  <key>CFBundleDisplayName</key><string>BLUESECC Tor Map</string>
  <key>CFBundleIdentifier</key><string>com.bluesecc.tormap</string>
  <key>CFBundleExecutable</key><string>BluesecTorMap</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.1.1</string>
  <key>CFBundleVersion</key><string>3</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST

codesign --force --deep -s - "$APP"
echo "[+] built: $PWD/$APP"
