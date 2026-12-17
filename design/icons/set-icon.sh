#!/bin/bash
# Ставит вариант в приложение: set-icon.sh 1-wave | 2-talk | 3-text
# Собирает Resources/AppIcon.icns; если есть <вариант>-small.png, он идёт в размеры 16 и 32 px.
set -euo pipefail
cd "$(dirname "$0")"; V="${1:?какой вариант: 1-wave, 2-talk или 3-text}"
[ -f "$V.png" ] || { echo "нет $V.png" >&2; exit 1; }
SMALL="$V.png"; [ -f "$V-small.png" ] && SMALL="$V-small.png"
T="$(mktemp -d)"; S="$T/AppIcon.iconset"; mkdir "$S"
put() { sips -z "$2" "$2" "$1" --out "$S/icon_$3.png" >/dev/null; }
put "$SMALL" 16 16x16; put "$SMALL" 32 16x16@2x; put "$SMALL" 32 32x32
put "$V.png" 64 32x32@2x; put "$V.png" 128 128x128; put "$V.png" 256 128x128@2x
put "$V.png" 256 256x256; put "$V.png" 512 256x256@2x; put "$V.png" 512 512x512; put "$V.png" 1024 512x512@2x
iconutil -c icns "$S" -o ../../Resources/AppIcon.icns
rm -rf "$T"; echo "готово: Resources/AppIcon.icns из $V"
