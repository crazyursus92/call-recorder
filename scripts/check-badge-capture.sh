#!/bin/bash
# Видна ли плашка записи на скриншотах и в ScreenCaptureKit. Запускает --diagnose-app (временный CALLRECORDER_HOME,
# 15 с записи, без иконки/хоткеев/звука) и проверяет захват. Экран должен быть разблокирован.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="$(mktemp -d)"
open -n build/CallRecorder.app --args --diagnose-app "$OUT/diag" --start-after 1 --seconds 15 \
    --no-status-item --no-control-window --no-sound --no-hotkeys
sleep 5
PID="$(pgrep -f "diagnose-app $OUT/diag" | head -1)"
[ -n "$PID" ] || { echo "диагностический процесс не найден" >&2; exit 1; }
swift scripts/badge-capture-check.swift "$PID" "$OUT"
while pgrep -f "diagnose-app $OUT/diag" >/dev/null; do sleep 1; done
echo "Результаты: $OUT"
