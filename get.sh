#!/bin/sh
# Xray Smart by @mynameisvyach — see LICENSE in mynameisvyach/Xray-Smart
set -eu
umask 077
[ "$(id -u)" = 0 ] || { echo 'Требуются права root.' >&2; exit 1; }
base=https://raw.githubusercontent.com/mynameisvyach/Xray-Smart/main
dir=$(mktemp -d /tmp/xs.XXXXXX)
timer=''
cleanup() {
    rc=$?
    trap - EXIT INT TERM HUP
    if [ -n "$timer" ]; then kill "$timer" 2>/dev/null || true; wait "$timer" 2>/dev/null || true; fi
    rm -rf "$dir"
    if [ "$rc" != 0 ]; then echo "Xray Smart остановлен с кодом $rc. Проверь сообщения выше." >&2; fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
cd "$dir"
(
    elapsed=0
    while sleep 5; do
        elapsed=$((elapsed+5))
        printf '  … Xray Smart · прошло %s с\n' "$elapsed"
    done
) &
timer=$!
runtime=/usr/libexec/xray-smart/runtime.sh
[ ! -r "$runtime" ] || . "$runtime"
fetch() {
    name=$1
    printf 'Загрузка %s напрямую\n' "$name"
    rm -f "$name"
    if command -v curl >/dev/null; then
        curl -q --proto '=https' --proto-redir '=https' --proxy '' --connect-timeout 6 -m 45 -fL# "$base/$name" -o "$name" && return 0
    elif wget -O "$name" "$base/$name"; then return 0; fi
    if command -v smart_ports >/dev/null && command -v smart_get >/dev/null; then
        for via in $(smart_ports); do
            [ "$via" != 0 ] || continue
            echo "Повтор через VLESS №$((via-10840))"
            smart_get "$via" --connect-timeout 6 -m 45 -o "$name" "$base/$name" && return 0
        done
    fi
    echo "Не удалось получить $name с GitHub." >&2
    return 1
}
echo '[1/6] Проверяю выпуск Xray Smart'
fetch update.json
expected=$(awk -F'"' '/"sha256"/ {print $4}' update.json)
case "$expected" in *[!a-f0-9]*|'') echo 'Некорректный SHA-256 в update.json.'; exit 1;; esac
[ "${#expected}" = 64 ] || { echo 'Неверная длина SHA-256.'; exit 1; }
echo '[2/6] Скачиваю установщик'
fetch install.sh
echo '[3/6] Сверяю SHA-256 и проверяю синтаксис'
[ "$(sha256sum install.sh | cut -d ' ' -f1)" = "$expected" ] || { echo 'SHA-256 не совпадает. Установщик не запущен.'; exit 1; }
sh -n install.sh
echo 'SHA-256 совпадает.'
sh ./install.sh
echo 'Готово. LuCI → Службы → Xray Smart'
