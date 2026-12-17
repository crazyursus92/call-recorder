#!/bin/bash
# Картинки 1024 и общий лист просмотра через установленный Chrome, без новых программ.
set -euo pipefail
cd "$(dirname "$0")"; python3 draw.py
C="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"; P="$(mktemp -d)"
shot() { "$C" --headless --disable-gpu --hide-scrollbars --user-data-dir="$P" --default-background-color=00000000 --window-size="$3" --screenshot="$PWD/$2" "file://$PWD/$1" 2>/dev/null; }
for n in 1-wave 1-wave-small 2-talk 3-text; do shot "$n.svg" "$n.png" 1024,1024; done
shot preview.html preview.png 1420,1230
rm -rf "$P"
