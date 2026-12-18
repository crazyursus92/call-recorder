#!/bin/bash
# Снимок значка строки меню: прежний микрофон (бледный), ожидание, запись и системные значки для масштаба.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; OUT="${1:-$HERE/status-preview.png}"; T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
cp "$HERE/status-preview.swift" "$T/main.swift"   # верхнеуровневый код с несколькими файлами только в main.swift
swiftc -O -o "$T/preview" "$HERE/../../Sources/CallRecorder/StatusIcon.swift" "$T/main.swift"
"$T/preview" "$OUT"; echo "$OUT"
