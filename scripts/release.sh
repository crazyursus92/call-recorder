#!/bin/bash
# Выпуск версии обновлений: сборка приложения, архив ditto, latest.json, подпись Ed25519
# и самопроверка «как сделает приложение». Кладёт всё в dist/<version>-<build>/ и НИКУДА не отправляет.
#   scripts/release.sh <version> --public-key <base64> --key-file <path>
#     [--feed <url>] [--notes <file>] [--build N] [--allow-dirty] [--app <готовый.app>] [--dist <папка>]
# --feed: адрес latest.json, по умолчанию последний выпуск (release) репозитория приложения на GitHub.
# --app: готовый бандл с настроенными обновлениями, сборка не запускается (так проверяет test-release.sh).
# UPDATECTL: путь к готовому updatectl; иначе программа собирается через swift build --product updatectl.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"

die() { echo "ошибка: $*" >&2; exit 1; }

VERSION="" KEY_FILE="" NOTES="" BUILD="" APP="" DIST="" ALLOW_DIRTY=0
FEED="https://github.com/crazyursus92/call-recorder/releases/latest/download/latest.json"
PUB_KEYS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --allow-dirty) ALLOW_DIRTY=1; shift; continue ;;
    -h|--help) sed -n '2,8p' "$0"; exit 0 ;;
    --feed|--public-key|--key-file|--notes|--build|--app|--dist)
      [ $# -ge 2 ] || die "нет значения у $1"
      case "$1" in
        --feed) FEED="$2" ;;
        --public-key) PUB_KEYS+=("$2") ;;
        --key-file) KEY_FILE="$2" ;;
        --notes) NOTES="$2" ;;
        --build) BUILD="$2" ;;
        --app) APP="$2" ;;
        --dist) DIST="$2" ;;
      esac
      shift 2 ;;
    -*) die "неизвестный флаг: $1" ;;
    *) [ -z "$VERSION" ] || die "лишний аргумент: $1"; VERSION="$1"; shift ;;
  esac
done

[ -n "$VERSION" ] || die "укажите версию: scripts/release.sh <version> --public-key ... (подробнее --help)"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "версия должна быть N.N.N, получено: $VERSION"
[ ${#PUB_KEYS[@]} -gt 0 ] || die "нужен --public-key <base64> (открытый ключ Ed25519)"
for key in "${PUB_KEYS[@]}"; do
  [[ "$key" =~ ^[A-Za-z0-9+/]+={0,2}$ ]] || die "открытый ключ не base64: $key"
  n=$({ printf '%s' "$key" | base64 -D 2>/dev/null || true; } | wc -c | tr -d ' ')
  [ "$n" = 32 ] || die "открытый ключ Ed25519 должен быть 32 байта, получено $n: $key"
done
[ -n "$FEED" ] || die "нужен --feed <https-адрес latest.json>"
[[ "$FEED" =~ ^https://[^/[:space:]]+[^[:space:]]*$ ]] || die "адрес обновлений только https и без пробелов: $FEED"
[ -n "$KEY_FILE" ] || die "нужен --key-file <файл секретного ключа> (создаётся updatectl keygen)"
[ -f "$KEY_FILE" ] && [ -r "$KEY_FILE" ] || die "файл ключа не читается: $KEY_FILE"
if [ -n "$NOTES" ]; then [ -f "$NOTES" ] || die "нет файла заметок: $NOTES"; fi

# По незакоммиченным правкам выпуск нельзя воспроизвести из истории; --allow-dirty только для проверки.
DIRTY="$(git status --porcelain)"
if [ -n "$DIRTY" ]; then
  if [ "$ALLOW_DIRTY" = 1 ]; then
    echo "==> ПРЕДУПРЕЖДЕНИЕ: незакоммиченные правки (--allow-dirty), выпуск проверочный"
  else
    printf '%s\n' "$DIRTY" >&2
    die "в репозитории незакоммиченные правки: закоммитьте их или повторите с --allow-dirty (только для проверки)"
  fi
fi

if [ -z "$BUILD" ]; then BUILD="$(git rev-list --count HEAD)"; fi
[[ "$BUILD" =~ ^[0-9]+$ ]] || die "номер сборки должен быть целым числом: $BUILD"

if [ -n "$APP" ]; then
  [ -d "$APP" ] || die "нет бандла: $APP"
  APP="$(cd "$APP" && pwd)"
  [[ "$APP" == */CallRecorder.app ]] || die "бандл должен называться CallRecorder.app: $APP"
  echo "==> готовый бандл: $APP (сборка не запускается)"
else
  echo "==> сборка приложения $VERSION ($BUILD)"
  KEYS_JOINED="$(IFS=,; printf '%s' "${PUB_KEYS[*]}")"
  APP_VERSION="$VERSION" APP_BUILD="$BUILD" UPDATE_FEED_URL="$FEED" UPDATE_PUBLIC_KEYS="$KEYS_JOINED" \
    "$ROOT/scripts/build-app.sh"
  APP="${APP_OUTPUT:-$ROOT/build/CallRecorder.app}"
fi
[ -d "$APP" ] || die "нет бандла после сборки: $APP"

plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$APP/Contents/Info.plist" 2>/dev/null || die "в Info.plist бандла нет $1"; }
BUNDLE_ID="$(plist CFBundleIdentifier)"
MIN_OS="$(plist LSMinimumSystemVersion)"
[ "$(plist CFBundleShortVersionString)" = "$VERSION" ] || die "в бандле версия $(plist CFBundleShortVersionString), а выпуск для $VERSION"
[ "$(plist CFBundleVersion)" = "$BUILD" ] || die "в бандле сборка $(plist CFBundleVersion), а выпуск для $BUILD"
PLIST_FEED="$(plist CRUpdateFeedURL)"
[[ "$PLIST_FEED" =~ ^https:// ]] || die "CRUpdateFeedURL в бандле должен быть https: $PLIST_FEED"
# Подпись проверяется ключами ТЕКУЩЕГО приложения (проверка 1 контракта), а не аргументами выпуска.
VERIFY_ARGS=()
i=0
while key="$(/usr/libexec/PlistBuddy -c "Print :CRUpdatePublicKeys:$i" "$APP/Contents/Info.plist" 2>/dev/null)"; do
  VERIFY_ARGS+=(--public-key "$key")
  i=$((i + 1))
done
[ "$i" -gt 0 ] || die "в бандле нет CRUpdatePublicKeys: обновления не настроены"

UPDATECTL_BIN="${UPDATECTL:-}"
if [ -z "$UPDATECTL_BIN" ]; then
  SCRATCH="${SCRATCH_PATH:-$ROOT/.build}"
  SWIFT_ARGS=(-c release --disable-sandbox --scratch-path "$SCRATCH"
    --cache-path "$SCRATCH/cache" --config-path "$SCRATCH/config" --security-path "$SCRATCH/security")
  swift build "${SWIFT_ARGS[@]}" --product updatectl
  UPDATECTL_BIN="$(swift build "${SWIFT_ARGS[@]}" --show-bin-path)/updatectl"
fi
[ -x "$UPDATECTL_BIN" ] || die "нет исполняемого updatectl: $UPDATECTL_BIN"

DIST="${DIST:-$ROOT/dist}/$VERSION-$BUILD"
mkdir -p "$DIST"
ARCHIVE="CallRecorder-$VERSION-$BUILD.zip"
echo "==> архив $ARCHIVE (ditto -c -k --keepParent)"
ditto -c -k --keepParent "$APP" "$DIST/$ARCHIVE"
SIZE="$(stat -f%z "$DIST/$ARCHIVE")"
SHA="$(shasum -a 256 "$DIST/$ARCHIVE" | cut -d' ' -f1)"
PUBLISHED="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

python3 - "$DIST/latest.json" "$BUNDLE_ID" "$VERSION" "$BUILD" "$MIN_OS" "$ARCHIVE" "$SIZE" "$SHA" "$PUBLISHED" "$NOTES" <<'PY'
import json, sys
out, bundle_id, version, build, min_os, archive, size, sha, published, notes_path = sys.argv[1:11]
notes = open(notes_path, encoding="utf-8").read() if notes_path else ""
manifest = {"schema": 1, "bundle_id": bundle_id, "version": version, "build": int(build),
            "min_os": min_os, "archive": archive, "size": int(size), "sha256": sha,
            "published_at": published, "notes": notes}
with open(out, "w", encoding="utf-8") as f:
    json.dump(manifest, f, ensure_ascii=False, indent=2)
    f.write("\n")
PY

echo "==> подпись latest.json"
"$UPDATECTL_BIN" sign --key-file "$KEY_FILE" "$DIST/latest.json" >/dev/null

echo "==> самопроверка: распаковываю и сверяю всё, как сделает приложение"
CHECK="$(mktemp -d)"
trap 'rm -rf "$CHECK"' EXIT
mkdir "$CHECK/unpacked"
ditto -x -k "$DIST/$ARCHIVE" "$CHECK/unpacked"
NEW_APP="$CHECK/unpacked/CallRecorder.app"
# Проверка 4: ровно один CallRecorder.app в пустой папке, без ссылок наружу.
entries="$(find "$CHECK/unpacked" -mindepth 1 -maxdepth 1)"
[ "$entries" = "$NEW_APP" ] || die "в архиве не ровно один CallRecorder.app сверху: $entries"

python3 - "$DIST/latest.json" "$DIST/$ARCHIVE" "$CHECK/unpacked" "$BUNDLE_ID" "$VERSION" "$BUILD" "$MIN_OS" "$NOTES" <<'PY'
import hashlib, json, os, plistlib, sys
manifest_path, archive_path, unpacked, bundle_id, version, build, min_os, notes_path = sys.argv[1:9]
m = json.load(open(manifest_path, encoding="utf-8"))
def check(ok, text):
    if not ok: sys.exit("самопроверка: " + text)
check(set(m) == {"schema", "bundle_id", "version", "build", "min_os", "archive", "size", "sha256", "published_at", "notes"},
      "набор полей latest.json не по контракту")
check(m["schema"] == 1, "schema не 1")
check(m["bundle_id"] == bundle_id, "bundle_id не совпадает с приложением")
check(m["version"] == version, "version не совпадает")
check(m["build"] == int(build), "build не совпадает")
check(m["min_os"] == min_os, "min_os не совпадает")
check(m["archive"] == os.path.basename(archive_path), "имя архива не совпадает")
check("/" not in m["archive"] and ".." not in m["archive"], "в archive есть путь")
data = open(archive_path, "rb").read()
check(m["size"] == len(data), "size не совпадает")
check(m["sha256"] == hashlib.sha256(data).hexdigest(), "sha256 не совпадает")
notes = open(notes_path, encoding="utf-8").read() if notes_path else ""
check(m["notes"] == notes, "notes не совпадают")
root = os.path.realpath(unpacked)
for dirpath, dirnames, filenames in os.walk(unpacked):
    for name in dirnames + filenames:
        p = os.path.join(dirpath, name)
        if os.path.islink(p):
            check(os.path.realpath(p).startswith(root + os.sep), "ссылка наружу: " + p)
with open(os.path.join(unpacked, "CallRecorder.app", "Contents", "Info.plist"), "rb") as f:
    p = plistlib.load(f)
check(p["CFBundleIdentifier"] == m["bundle_id"], "bundle id распакованного приложения не совпадает")
check(p["CFBundleShortVersionString"] == m["version"], "версия распакованного приложения не совпадает")
check(p["CFBundleVersion"] == str(m["build"]), "сборка распакованного приложения не совпадает")
print("    latest.json, размер, sha256, ссылки, plist распакованного: совпадают")
PY

# Проверка 5: подпись распакованного приложения.
codesign --verify --deep --strict "$NEW_APP" || die "codesign --verify --deep --strict распакованного приложения не прошёл"
# Проверка 1: подпись latest.json ключами текущего приложения.
"$UPDATECTL_BIN" verify "${VERIFY_ARGS[@]}" "$DIST/latest.json" >/dev/null \
  || die "подпись latest.json не подходит ключам из Info.plist приложения"

# Проверка 6 и честный текст про подпись: какая она у приложения и что это значит для разрешений.
SIG_INFO="$(codesign -dvv "$APP" 2>&1)"
if printf '%s\n' "$SIG_INFO" | grep -q 'Signature=adhoc'; then
  echo "==> подпись приложения: временная (ad-hoc)"
  echo "    ПРЕДУПРЕЖДЕНИЕ: после каждого обновления macOS считает программу новой — микрофон, системный звук,"
  echo "    запись экрана и Accessibility придётся выдавать заново; Связка ключей тоже может переспросить."
else
  AUTH="$(printf '%s\n' "$SIG_INFO" | { grep '^Authority=' || true; } | head -1)"
  echo "==> подпись приложения: сертификат (${AUTH#Authority=})"
  DR="$(codesign -d --requirements - "$APP" 2>/dev/null | { sed -n 's/^# designated => //p; s/^designated => //p' || true; })"
  DR="${DR%%$'\n'*}"
  [ -n "$DR" ] || die "не прочитал designated requirement текущего приложения"
  codesign --verify --strict -R "=$DR" "$NEW_APP" \
    || die "распакованное приложение не удовлетворяет designated requirement текущего"
fi

# Место для нотаризации. Сейчас её нет: нужен Developer ID (платный сертификат Apple) и учётная запись Apple.
# Без нотаризации macOS не даст просто открыть скачанное приложение на чужом Mac. Команды появятся здесь,
# когда будет Developer ID. Этот сценарий ничего никуда не отправляет.
echo "==> нотаризация: пропущена — нужен Developer ID (для чужих Mac; локальная установка работает и без неё)"
echo "==> готово: $DIST"
echo "    latest.json, latest.json.sig, $ARCHIVE"
echo "==> никуда не отправлено: выложите три файла сами — latest.json по адресу $FEED, архив рядом с ним"
