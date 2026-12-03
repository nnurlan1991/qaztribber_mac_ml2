#!/bin/bash
# Собирает приложение и упаковывает в LiteApp/build/QaztribberNative_macOS_arm64.dmg (с ярлыком «Программы»).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
"$HERE/build_app.sh"
STAGE="$HERE/build/dmg"
DMG="$HERE/build/QaztribberNative_macOS_arm64.dmg"
rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"
cp -R "$HERE/build/Qaztribber Native.app" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "Qaztribber Native" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG" >/dev/null
rm -rf "$STAGE"
echo "DMG: $DMG ($(du -h "$DMG" | cut -f1))"
