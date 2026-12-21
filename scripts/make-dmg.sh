#!/bin/bash
# Packs build/BLUESECC Tor Map.app into build/TorBlue.dmg: the app plus an Applications
# shortcut to drag it onto, with the app icon as the disk icon. Run ./build.sh first.
set -euo pipefail
cd "$(dirname "$0")/.."

APP="build/BLUESECC Tor Map.app"
DMG="build/TorBlue.dmg"
VOL="TorBlue"
[ -d "$APP" ] || { echo "[-] $APP not found: run ./build.sh first" >&2; exit 1; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/torblue-dmg.XXXXXX")
cleanup() { hdiutil detach -quiet "$WORK/mnt" 2>/dev/null || true; rm -rf "$WORK"; }
trap cleanup EXIT

mkdir "$WORK/stage" "$WORK/mnt"
ditto "$APP" "$WORK/stage/BLUESECC Tor Map.app"
ln -s /Applications "$WORK/stage/Applications"
cp "$APP/Contents/Resources/AppIcon.icns" "$WORK/stage/.VolumeIcon.icns"

hdiutil create -quiet -volname "$VOL" -srcfolder "$WORK/stage" -fs HFS+ -format UDRW -ov "$WORK/rw.dmg"
# mounted privately (not shown in Finder) to set the custom-icon flag on the disk itself
hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$WORK/mnt" "$WORK/rw.dmg"
xattr -wx com.apple.FinderInfo "0000000000000000040000000000000000000000000000000000000000000000" "$WORK/mnt"
hdiutil detach -quiet "$WORK/mnt"

rm -f "$DMG"
hdiutil convert -quiet "$WORK/rw.dmg" -format UDZO -imagekey zlib-level=9 -o "$DMG"
hdiutil verify -quiet "$DMG"
echo "[+] built: $DMG ($(du -h "$DMG" | cut -f1))"
shasum -a 256 "$DMG"
