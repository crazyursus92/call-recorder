#!/bin/bash
# Сборка build/CallRecorder.app: release-сборка, бандл, подпись.
# SIGN_IDENTITY — имя/хеш сертификата; иначе build/.sign-identity; иначе первая Apple Development (по SHA-1); иначе ad-hoc.
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$PWD"
APP="${APP_OUTPUT:-$ROOT/build/CallRecorder.app}"
[[ "$APP" = /*/CallRecorder.app ]] || { echo "APP_OUTPUT должен быть абсолютным путём к CallRecorder.app" >&2; exit 1; }
SCRATCH="${SCRATCH_PATH:-$ROOT/.build}"
PROCESSING_SCRATCH="${PROCESSING_SCRATCH_PATH:-${TMPDIR:-/tmp}/CallRecorder-processing-swiftpm}"
BUILD_ARGS=(-c release --disable-sandbox --scratch-path "$SCRATCH"
  --cache-path "$SCRATCH/cache" --config-path "$SCRATCH/config" --security-path "$SCRATCH/security")
PROCESSING_ARGS=(-c release --disable-sandbox --package-path "$ROOT/ProcessingRuntime" --scratch-path "$PROCESSING_SCRATCH"
  --cache-path "$PROCESSING_SCRATCH/cache" --config-path "$PROCESSING_SCRATCH/config" --security-path "$PROCESSING_SCRATCH/security")

# SwiftPM ставит отметку SDK по минимальной macOS (14.0), и система рисует окна в старом виде.
# С отметкой настоящего SDK она даёт нынешний вид; минимальная macOS не меняется.
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
BUILD_ARGS+=(-Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker "$SDK_VERSION")

echo "==> release: CallRecorder, SpeakerRuntime, LibraryRuntime и ProcessingRuntime"
swift build "${BUILD_ARGS[@]}" --product CallRecorder
swift build "${BUILD_ARGS[@]}" --product SpeakerRuntime
swift build "${BUILD_ARGS[@]}" --product LibraryRuntime
swift build "${BUILD_ARGS[@]}" --product callrec-mcp
swift build "${PROCESSING_ARGS[@]}" --product ProcessingRuntime
BIN_DIR="$(swift build "${BUILD_ARGS[@]}" --show-bin-path)"
PROCESSING_BIN_DIR="$(swift build "${PROCESSING_ARGS[@]}" --show-bin-path)"
BIN="$BIN_DIR/CallRecorder"
MCP="$BIN_DIR/callrec-mcp"
RUNTIME="$BIN_DIR/libSpeakerRuntime.dylib"
LIBRARY_RUNTIME="$BIN_DIR/libLibraryRuntime.dylib"
PROCESSING_RUNTIME="$PROCESSING_BIN_DIR/libProcessingRuntime.dylib"
[ -x "$BIN" ] || { echo "Не найден бинарник $BIN" >&2; exit 1; }
[ -x "$MCP" ] || { echo "Не найден бинарник $MCP" >&2; exit 1; }
[ -f "$RUNTIME" ] || { echo "Не найдена библиотека $RUNTIME" >&2; exit 1; }
[ -f "$LIBRARY_RUNTIME" ] || { echo "Не найдена библиотека $LIBRARY_RUNTIME" >&2; exit 1; }
[ -f "$PROCESSING_RUNTIME" ] || { echo "Не найдена библиотека $PROCESSING_RUNTIME" >&2; exit 1; }

echo "==> бандл $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/CallRecorder"
cp "$MCP" "$APP/Contents/MacOS/callrec-mcp"
cp "$RUNTIME" "$APP/Contents/Frameworks/libSpeakerRuntime.dylib"
cp "$LIBRARY_RUNTIME" "$APP/Contents/Frameworks/libLibraryRuntime.dylib"
cp "$PROCESSING_RUNTIME" "$APP/Contents/Frameworks/libProcessingRuntime.dylib"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources/Licenses"
cp "$PROCESSING_SCRATCH/checkouts/argmax-oss-swift/LICENSE" "$APP/Contents/Resources/Licenses/WhisperKit.txt"
cp "$PROCESSING_SCRATCH/checkouts/argmax-oss-swift/NOTICES" "$APP/Contents/Resources/Licenses/WhisperKit-NOTICES.txt"
cp "$PROCESSING_SCRATCH/checkouts/FluidAudio/LICENSE" "$APP/Contents/Resources/Licenses/FluidAudio.txt"
cp "$PROCESSING_SCRATCH/checkouts/FluidAudio/ThirdPartyLicenses/fastcluster-LICENSE.md" "$APP/Contents/Resources/Licenses/fastcluster.txt"
cp "$PROCESSING_SCRATCH/checkouts/FluidAudio/ThirdPartyLicenses/vbx-LICENSE.md" "$APP/Contents/Resources/Licenses/VBx.txt"
cp "$ROOT/LICENSE" "$APP/Contents/Resources/Licenses/CallRecorder.txt"
cp "$ROOT/THIRD_PARTY_NOTICES.md" "$APP/Contents/Resources/Licenses/THIRD_PARTY_NOTICES.md"
printf 'APPL????' > "$APP/Contents/PkgInfo"
# Прочие ресурсы (иконки и т. п.), если появятся
find "$ROOT/Resources" -mindepth 1 -maxdepth 1 ! -name Info.plist -exec cp -R {} "$APP/Contents/Resources/" \;

# Необязательные значения обновления подставляются в Info.plist готового бандла до подписи.
# Без них сборка прежняя. Сценарий выпуска проверяет этот блок, извлекая его по меткам BEGIN/END UPDATE-PLIST.
# BEGIN UPDATE-PLIST
if [ -n "${APP_VERSION:-}" ] || [ -n "${APP_BUILD:-}" ] || [ -n "${UPDATE_FEED_URL:-}" ] || [ -n "${UPDATE_PUBLIC_KEYS:-}" ]; then
  PLIST="$APP/Contents/Info.plist"
  KEY_COUNT=0
  if [ -n "${APP_VERSION:-}" ]; then
    [[ "$APP_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "APP_VERSION должен быть N.N.N, получено: $APP_VERSION" >&2; exit 1; }
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $APP_VERSION" "$PLIST"
  fi
  if [ -n "${APP_BUILD:-}" ]; then
    [[ "$APP_BUILD" =~ ^[0-9]+$ ]] || { echo "APP_BUILD должен быть целым числом, получено: $APP_BUILD" >&2; exit 1; }
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $APP_BUILD" "$PLIST"
  fi
  if [ -n "${UPDATE_FEED_URL:-}" ]; then
    [[ "$UPDATE_FEED_URL" =~ ^https://[^/[:space:]]+[^[:space:]]*$ ]] || { echo "UPDATE_FEED_URL должен быть https-адресом без пробелов, получено: $UPDATE_FEED_URL" >&2; exit 1; }
    /usr/libexec/PlistBuddy -c "Add :CRUpdateFeedURL string $UPDATE_FEED_URL" "$PLIST"
  fi
  if [ -n "${UPDATE_PUBLIC_KEYS:-}" ]; then
    /usr/libexec/PlistBuddy -c "Add :CRUpdatePublicKeys array" "$PLIST"
    IFS=',' read -ra UPDATE_KEYS <<< "$UPDATE_PUBLIC_KEYS"
    for key in ${UPDATE_KEYS[@]+"${UPDATE_KEYS[@]}"}; do
      [[ "$key" =~ ^[A-Za-z0-9+/]+={0,2}$ ]] || { echo "UPDATE_PUBLIC_KEYS: ключ не base64: $key" >&2; exit 1; }
      key_bytes=$({ printf '%s' "$key" | base64 -D 2>/dev/null || true; } | wc -c | tr -d ' ')
      [ "$key_bytes" = 32 ] || { echo "UPDATE_PUBLIC_KEYS: ключ Ed25519 должен быть 32 байта, получено $key_bytes" >&2; exit 1; }
      /usr/libexec/PlistBuddy -c "Add :CRUpdatePublicKeys: string $key" "$PLIST"
      KEY_COUNT=$((KEY_COUNT + 1))
    done
    [ "$KEY_COUNT" -gt 0 ] || { echo "UPDATE_PUBLIC_KEYS: ни одного ключа" >&2; exit 1; }
  fi
  echo "==> обновления в Info.plist: версия ${APP_VERSION:-прежняя}, сборка ${APP_BUILD:-прежняя}, адрес ${UPDATE_FEED_URL:-нет}, ключей $KEY_COUNT"
fi
# END UPDATE-PLIST

# Идентичность выбирается детерминированно: SIGN_IDENTITY → build/.sign-identity → первая Apple Development
# по сортировке SHA-1. Выбор сохраняется, чтобы следующие сборки подписывались тем же сертификатом (иначе TCC сбросит права).
ID_FILE="$ROOT/build/.sign-identity"
IDENTITY="${SIGN_IDENTITY:-}"
SOURCE="SIGN_IDENTITY"
if [ -z "$IDENTITY" ] && [ -s "$ID_FILE" ]; then
  IDENTITY="$(head -1 "$ID_FILE" | tr -d '[:space:]')"
  SOURCE="$ID_FILE"
fi
if [ -z "$IDENTITY" ]; then
  IDENTITY="$(security find-identity -v -p codesigning | grep 'Apple Development' \
    | sed -E 's/^ *[0-9]+\) ([0-9A-F]+) .*/\1/' | sort -u | head -1 || true)"
  SOURCE="первая Apple Development по SHA-1"
fi
if [ -n "$IDENTITY" ] && [ "$IDENTITY" != "-" ] && [ "$APP" = "$ROOT/build/CallRecorder.app" ]; then
  mkdir -p "$ROOT/build"
  printf '%s\n' "$IDENTITY" > "$ID_FILE"
  echo "==> идентичность подписи: $IDENTITY ($SOURCE), сохранена в build/.sign-identity"
fi

# Без hardened runtime и без sandbox. Идентификатор фиксируем, чтобы TCC узнавал приложение между сборками.
if [ -n "$IDENTITY" ]; then
  codesign --force --sign "$IDENTITY" --timestamp=none "$APP/Contents/Frameworks/libSpeakerRuntime.dylib"
  codesign --force --sign "$IDENTITY" --timestamp=none "$APP/Contents/Frameworks/libLibraryRuntime.dylib"
  codesign --force --sign "$IDENTITY" --timestamp=none "$APP/Contents/Frameworks/libProcessingRuntime.dylib"
  codesign --force --sign "$IDENTITY" --identifier org.aozhiganov.callrecorder.mcp --timestamp=none "$APP/Contents/MacOS/callrec-mcp"
  codesign --force --sign "$IDENTITY" --identifier org.aozhiganov.callrecorder --timestamp=none "$APP"
else
  echo "ПРЕДУПРЕЖДЕНИЕ: нет сертификата Apple Development, подписываю ad-hoc — права TCC могут сбрасываться после каждой сборки." >&2
  codesign --force --sign - "$APP/Contents/Frameworks/libSpeakerRuntime.dylib"
  codesign --force --sign - "$APP/Contents/Frameworks/libLibraryRuntime.dylib"
  codesign --force --sign - "$APP/Contents/Frameworks/libProcessingRuntime.dylib"
  codesign --force --sign - --identifier org.aozhiganov.callrecorder.mcp "$APP/Contents/MacOS/callrec-mcp"
  codesign --force --sign - --identifier org.aozhiganov.callrecorder "$APP"
fi

codesign --verify --deep --strict "$APP"
codesign -dvv "$APP" 2>&1 | grep -E 'Identifier|Authority|TeamIdentifier|Signature|flags' || true
echo "==> готово: $APP"
