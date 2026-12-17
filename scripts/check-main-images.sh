#!/bin/bash
# Проверка по загруженным образам: основной процесс не загружает SwiftUI, процесс `--library` — загружает.
# Основное приложение не запускается: `--process` без аргументов печатает подсказку и выходит, но dyld успевает
# загрузить все образы бинарника (и все библиотеки, на которые он ссылается).
# Использование: scripts/check-main-images.sh [путь к CallRecorder.app]
set -uo pipefail
APP="${1:-$(cd "$(dirname "$0")/.." && pwd)/build/CallRecorder.app}"
BIN="$APP/Contents/MacOS/CallRecorder"
[ -x "$BIN" ] || { echo "нет $BIN" >&2; exit 2; }
# Самопроверка: сборка старше режима `--process` запустила бы приложение целиком, а этого здесь делать нельзя.
# Режим появился вместе с libProcessingRuntime.dylib: нет её в бандле — не запускаем.
[ -f "$APP/Contents/Frameworks/libProcessingRuntime.dylib" ] || { echo "сборка без --process: отказываюсь запускать" >&2; exit 2; }
out="$(CALLRECORDER_HOME="$(mktemp -d)" DYLD_PRINT_LIBRARIES=1 "$BIN" --process 2>&1 >/dev/null | grep -E '^dyld' || true)"
echo "образов в основном процессе: $(printf '%s\n' "$out" | wc -l | tr -d ' ')"
if printf '%s\n' "$out" | grep -E '/SwiftUI\.framework/|libswiftSwiftUI|LibraryRuntime'; then
  echo "FAIL: основной процесс загрузил SwiftUI или библиотеку окна"; exit 1
fi
echo "OK: SwiftUI.framework и LibraryRuntime в основном процессе не загружены"
printf '%s\n' "$out" | grep -E 'SwiftUICore' | sed 's/^/  (системная зависимость) /' || true
