#!/bin/bash
# Проверка всего пути выпуска без полной сборки: поддельный маленький .app, временный ключ,
# блок Info.plist из build-app.sh, release.sh с самопроверкой, отказ на подделку и утечку секрета.
# Сети нет, в Связку ключей ничего не пишется, ключи только во временной папке.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

ok() { echo "OK: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
pb() { /usr/libexec/PlistBuddy -c "$1" "$2"; }
expect_fail() { if "$@" >"$TMP/expect.log" 2>&1; then fail "ожидался отказ: $*"; fi; }

make_app() { # make_app <папка.app> <версия> <сборка> — маленький бандл с настоящим Mach-O внутри
  mkdir -p "$1/Contents/MacOS"
  printf 'int main(void){return 0;}' | cc -x c -o "$1/Contents/MacOS/CallRecorder" -
  cat > "$1/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>CallRecorder</string>
<key>CFBundleIdentifier</key><string>org.aozhiganov.callrecorder</string>
<key>CFBundleName</key><string>CallRecorder</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$2</string>
<key>CFBundleVersion</key><string>$3</string>
<key>LSMinimumSystemVersion</key><string>14.2</string>
</dict></plist>
EOF
}

echo "==> updatectl: компиляция и ключи"
swiftc -O "$ROOT/Sources/updatectl/"*.swift -o "$TMP/updatectl"
PUB="$("$TMP/updatectl" keygen --out "$TMP/key")"
[ "$(stat -f%Lp "$TMP/key")" = 600 ] || fail "права файла ключа не 0600"
SEC_B64="$(base64 < "$TMP/key")"
case "$PUB" in *"$SEC_B64"*) fail "секрет попал в stdout keygen" ;; esac
cp "$TMP/key" "$TMP/key.copy"
expect_fail "$TMP/updatectl" keygen --out "$TMP/key"
cmp -s "$TMP/key" "$TMP/key.copy" || fail "keygen перезаписал существующий ключ"
ok "keygen: файл 0600, существующий не перезаписывает, секрет не печатает"

printf 'данные\n' > "$TMP/data"
SIGN_OUT="$("$TMP/updatectl" sign --key-file "$TMP/key" "$TMP/data")"
case "$SIGN_OUT" in *"$SEC_B64"*) fail "секрет попал в stdout sign" ;; esac
"$TMP/updatectl" verify --public-key "$PUB" "$TMP/data" >/dev/null || fail "своя подпись не принята"
printf 'другие\n' > "$TMP/data.bad"
cp "$TMP/data.sig" "$TMP/data.bad.sig"
expect_fail "$TMP/updatectl" verify --public-key "$PUB" "$TMP/data.bad"
PUB2="$("$TMP/updatectl" keygen --out "$TMP/key2")"
expect_fail "$TMP/updatectl" verify --public-key "$PUB2" "$TMP/data"
"$TMP/updatectl" verify --public-key "$PUB2" --public-key "$PUB" "$TMP/data" >/dev/null || fail "несколько ключей не работают"
ok "sign/verify: подпись верна, изменённые данные и чужой ключ отвергнуты"

echo "==> блок Info.plist из build-app.sh (без полной сборки)"
sed -n '/^# BEGIN UPDATE-PLIST$/,/^# END UPDATE-PLIST$/p' "$ROOT/scripts/build-app.sh" > "$TMP/update-plist.sh"
grep -q 'CRUpdatePublicKeys' "$TMP/update-plist.sh" || fail "блок UPDATE-PLIST не найден в build-app.sh"
FEED="https://example.com/callrecorder/latest.json"
make_app "$TMP/base.app" 0.0.1 1
run_block() { APP="$1" bash -e -o pipefail "$TMP/update-plist.sh"; }

cp -R "$TMP/base.app" "$TMP/plain.app"
run_block "$TMP/plain.app"
cmp -s "$TMP/base.app/Contents/Info.plist" "$TMP/plain.app/Contents/Info.plist" || fail "без переменных Info.plist изменился"
ok "без APP_VERSION/APP_BUILD/UPDATE_FEED_URL/UPDATE_PUBLIC_KEYS сборка прежняя"

mkdir "$TMP/work"
cp -R "$TMP/base.app" "$TMP/work/CallRecorder.app"
APP_VERSION=9.9.9 APP_BUILD=999 UPDATE_FEED_URL="$FEED" UPDATE_PUBLIC_KEYS="$PUB" run_block "$TMP/work/CallRecorder.app"
PL="$TMP/work/CallRecorder.app/Contents/Info.plist"
[ "$(pb 'Print :CFBundleShortVersionString' "$PL")" = 9.9.9 ] || fail "версия не подставлена"
[ "$(pb 'Print :CFBundleVersion' "$PL")" = 999 ] || fail "сборка не подставлена"
[ "$(pb 'Print :CRUpdateFeedURL' "$PL")" = "$FEED" ] || fail "адрес не подставлен"
[ "$(pb 'Print :CRUpdatePublicKeys:0' "$PL")" = "$PUB" ] || fail "ключ не подставлен"
cp -R "$TMP/base.app" "$TMP/two.app"
UPDATE_PUBLIC_KEYS="$PUB,$PUB2" run_block "$TMP/two.app"
[ "$(pb 'Print :CRUpdatePublicKeys:1' "$TMP/two.app/Contents/Info.plist")" = "$PUB2" ] || fail "второй ключ не подставлен"
ok "значения подставлены, два ключа работают"

for bad in 'APP_VERSION=1.2' 'APP_VERSION=abc' 'APP_BUILD=1.5' 'APP_BUILD=-3' \
           "UPDATE_FEED_URL=http://example.com/latest.json" "UPDATE_FEED_URL=https://" \
           'UPDATE_PUBLIC_KEYS=AAAA' 'UPDATE_PUBLIC_KEYS=не-base64!' 'UPDATE_PUBLIC_KEYS=,'; do
  cp -R "$TMP/base.app" "$TMP/bad.app"
  if env "$bad" APP="$TMP/bad.app" bash -e -o pipefail "$TMP/update-plist.sh" >"$TMP/expect.log" 2>&1; then
    fail "блок принял негодное значение: $bad"
  fi
  rm -rf "$TMP/bad.app"
done
ok "негодные версия, сборка, адрес и ключи отвергнуты"

echo "==> release.sh: весь путь на поддельном бандле"
codesign --force --sign - --identifier org.aozhiganov.callrecorder "$TMP/work/CallRecorder.app" 2>/dev/null
cat > "$TMP/notes.md" <<'EOF'
Что нового:
- проверка "кавычек" и обратного слэша \
- вторая строка
EOF
if ! UPDATECTL="$TMP/updatectl" "$ROOT/scripts/release.sh" 9.9.9 \
    --feed "$FEED" --public-key "$PUB" --key-file "$TMP/key" \
    --build 999 --allow-dirty --app "$TMP/work/CallRecorder.app" --dist "$TMP/dist" --notes "$TMP/notes.md" \
    > "$TMP/release.log" 2>&1; then
  cat "$TMP/release.log" >&2; fail "release.sh завершился ошибкой"
fi
D="$TMP/dist/9.9.9-999"
for f in latest.json latest.json.sig CallRecorder-9.9.9-999.zip; do
  [ -f "$D/$f" ] || fail "нет $D/$f"
done
grep -q 'ad-hoc' "$TMP/release.log" && grep -q 'ПРЕДУПРЕЖДЕНИЕ' "$TMP/release.log" \
  || fail "release.sh не предупредил про разрешения при временной подписи"
grep -q 'Developer ID' "$TMP/release.log" || fail "release.sh не написал про нотаризацию и Developer ID"
if grep -rqF "$SEC_B64" "$TMP/release.log" "$TMP/dist"; then fail "секретный ключ попал в журнал или файлы выпуска"; fi
ok "release.sh: файлы на месте, предупреждения есть, секрета в журнале и файлах нет"

echo "==> независимая проверка выпуска, как её сделает приложение"
"$TMP/updatectl" verify --public-key "$PUB" "$D/latest.json" >/dev/null || fail "подпись выпуска не проверяется"
mkdir "$TMP/unpacked"
ditto -x -k "$D/CallRecorder-9.9.9-999.zip" "$TMP/unpacked"
codesign --verify --deep --strict "$TMP/unpacked/CallRecorder.app" || fail "подпись распакованного не прошла"
[ "$(pb 'Print :CFBundleShortVersionString' "$TMP/unpacked/CallRecorder.app/Contents/Info.plist")" = 9.9.9 ] || fail "версия внутри архива не та"
[ "$(pb 'Print :CFBundleVersion' "$TMP/unpacked/CallRecorder.app/Contents/Info.plist")" = 999 ] || fail "сборка внутри архива не та"
python3 - "$D/latest.json" "$TMP/notes.md" <<'PY'
import json, sys
m = json.load(open(sys.argv[1], encoding="utf-8"))
assert m["schema"] == 1 and m["bundle_id"] == "org.aozhiganov.callrecorder"
assert m["build"] == 999 and m["version"] == "9.9.9"
assert m["notes"] == open(sys.argv[2], encoding="utf-8").read()
PY
ok "подпись, архив, plist и заметки совпадают"

mkdir "$TMP/tampered"
cp "$D/latest.json" "$D/latest.json.sig" "$TMP/tampered/"
printf ' ' >> "$TMP/tampered/latest.json"
expect_fail "$TMP/updatectl" verify --public-key "$PUB" "$TMP/tampered/latest.json"
ok "изменённый latest.json отвергнут"

if [ -n "$(git status --porcelain)" ]; then
  expect_fail env UPDATECTL="$TMP/updatectl" "$ROOT/scripts/release.sh" 9.9.9 \
    --feed "$FEED" --public-key "$PUB" --key-file "$TMP/key" --build 999 \
    --app "$TMP/work/CallRecorder.app" --dist "$TMP/dist-dirty"
  ok "без --allow-dirty отказался при незакоммиченных правках"
else
  echo "пропуск: репозиторий чист, отказ без --allow-dirty не проверить"
fi

echo "==> номер сборки из git rev-list --count HEAD (без --build)"
COUNT="$(git rev-list --count HEAD)"
mkdir "$TMP/src2"
make_app "$TMP/src2/CallRecorder.app" 9.9.8 "$COUNT"
UPDATE_FEED_URL="$FEED" UPDATE_PUBLIC_KEYS="$PUB" run_block "$TMP/src2/CallRecorder.app"
codesign --force --sign - --identifier org.aozhiganov.callrecorder "$TMP/src2/CallRecorder.app" 2>/dev/null
if ! UPDATECTL="$TMP/updatectl" "$ROOT/scripts/release.sh" 9.9.8 \
    --feed "$FEED" --public-key "$PUB" --key-file "$TMP/key" \
    --allow-dirty --app "$TMP/src2/CallRecorder.app" --dist "$TMP/dist2" > "$TMP/release2.log" 2>&1; then
  cat "$TMP/release2.log" >&2; fail "release.sh без --build завершился ошибкой"
fi
[ -f "$TMP/dist2/9.9.8-$COUNT/latest.json" ] || fail "номер сборки не равен git rev-list --count HEAD ($COUNT)"
python3 - "$TMP/dist2/9.9.8-$COUNT/latest.json" "$COUNT" <<'PY'
import json, sys
m = json.load(open(sys.argv[1], encoding="utf-8"))
assert m["build"] == int(sys.argv[2]) and m["notes"] == ""
PY
ok "номер сборки из git, заметки по умолчанию пустые"

echo "OK: путь выпуска проверен целиком (поддельный .app, временный ключ, без полной сборки и без сети)"
