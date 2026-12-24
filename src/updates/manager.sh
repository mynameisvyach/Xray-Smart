#!/bin/sh
set -eu
umask 077
ROOT=/etc/xray-smart
SYSTEM=/usr/libexec/xray-smart
. "$SYSTEM/runtime.sh"
mode=${1:-}
pin=${2:-}
if [ "$0" = "$SYSTEM/github-update.sh" ]; then
    runner=$(mktemp /tmp/xray-smart-runner.XXXXXX)
    trap 'rm -f "$runner"' EXIT
    trap 'exit 1' INT TERM HUP
    cp "$0" "$runner"
    rc=0
    sh "$runner" "$mode" "$pin" || rc=$?
    exit "$rc"
fi
base=https://raw.githubusercontent.com/mynameisvyach/Xray-Smart/main
status=/tmp/xray-smart-github.json
lock=/tmp/xray-smart-manager-update.lock
offer=$ROOT/github-offer.json
case "$mode" in
    daily|manual) ;;
    install) [ -d /tmp/xray-smart-web-job.lock ] || exit 2 ;;
    *) exit 2 ;;
esac
if [ "$mode" = daily ]; then
    for attempt in 1 2 3 4 5; do
        if [ ! -d /tmp/xray-smart-web-job.lock ] && [ ! -d /tmp/xray-smart-update.lock ] && [ ! -d /tmp/xray-smart-core.lock ] && [ ! -d /tmp/xray-smart-restore.lock ]; then break; fi
        sleep 60
    done
    [ ! -d /tmp/xray-smart-web-job.lock ] || exit 0
fi
for other in update restore core; do [ ! -d "/tmp/xray-smart-$other.lock" ] || exit 1; done
mkdir "$lock" 2>/dev/null || exit 1
touch "$lock/owner.$$" || { rmdir "$lock"; exit 1; }
work=''
trap 'rm -rf "$work";rm -f "$lock/owner.$$"; rmdir "$lock" 2>/dev/null || true' EXIT
trap 'exit 1' INT TERM HUP
work=$(mktemp -d /tmp/xray-smart-github.XXXXXX)
digest=''
version=''
report(){
    printf '%s\n' "$2"
    jq -n --argjson sequence "${sequence:-0}" --argjson available "$1" --arg digest "$digest" --arg version "$version" --arg message "$2" --arg checked "$(date -Iseconds)" \
        '{sequence:$sequence,available:$available,digest:$digest,version:$version,message:$message,checked:$checked}' > "$work/status"
    if [ "$1" = false ]; then
        [ -z "$digest" ] || rm -f "$offer"
    elif [ "$mode" != install ]; then
        cp "$work/status" "$offer.new" && mv "$offer.new" "$offer" || exit 1
    fi
    mv "$work/status" "$status"
}
valid_manifest(){
    jq -se 'length==1 and (.[0] | .schema==1 and
      (.sequence|type=="number" and .==floor and .>0 and .<=2147483647) and
      (.sha256|type=="string" and length==64 and (explode|all(.[];(.>=48 and .<=57) or (.>=97 and .<=102)))) and
      (.version|type=="string" and length>0 and length<=40 and (explode|all(.[];(.>=48 and .<=57) or (.>=65 and .<=90) or (.>=97 and .<=122) or .==45 or .==46))))' "$work/update.json" >/dev/null
}
if [ "$mode" = install ]; then
    echo 'Обновление · [1/6] Сверяю выпуск с последней проверкой' > /tmp/xray-smart-job-status
    offered=$(jq -r --argjson current "$(cat "$ROOT/release-sequence")" 'select(.available==true and .sequence>$current)|.digest' "$offer" 2>/dev/null || true)
    [ -n "$offered" ] && [ "$offered" = "$pin" ] || { echo 'Версия не совпадает с ночной проверкой.'; exit 1; }
fi
got=no
ports=$(smart_ports)
for via in $ports; do
    rm -f "$work/update.json"
    if smart_get "$via" --connect-timeout 4 --max-time 12 --max-filesize 4096 "$base/update.json" -o "$work/update.json" && valid_manifest; then got=yes; break; fi
done
[ "$got" = yes ] || { report false 'Не удалось получить данные о версии с GitHub.';exit 1; }
read -r version digest sequence <<MANIFEST
$(jq -r '[.version,.sha256,.sequence]|@tsv' "$work/update.json")
MANIFEST
current=$(cat "$ROOT/release-sequence")
case "$current" in ''|*[!0-9]*) report false 'Повреждён номер установленной версии.'; exit 1;; esac
if [ "$sequence" -lt "$current" ];then
    report false 'Получен устаревший выпуск. Установка отменена.'
    exit 1
fi
if [ "$sequence" -eq "$current" ]; then report false 'Установлена актуальная версия Xray Smart.';exit 0; fi
if [ "$mode" != install ]; then report true "Доступна версия $version"; exit 0; fi
if [ "$pin" != "$digest" ] || [ "$(jq -r .sequence "$offer")" != "$sequence" ] || [ "$(jq -r .version "$offer")" != "$version" ];then
    report false 'Выпуск изменился. Нажми «Проверить» ещё раз.'
    exit 1
fi
smart_storage_ready
echo 'Обновление · [2/6] Загружаю установщик' > /tmp/xray-smart-job-status
got=no
failure='Не удалось загрузить установщик. Текущая версия сохранена.'
for via in $ports; do
    rm -f "$work/install.sh"
    if smart_get "$via" --connect-timeout 5 --max-time 45 --max-filesize 1048576 "$base/install.sh" -o "$work/install.sh"; then
        echo 'Обновление · [3/6] Проверяю SHA-256' > /tmp/xray-smart-job-status
        if [ "$(sha256sum "$work/install.sh" | cut -d ' ' -f1)" != "$pin" ]; then
            failure='SHA-256 установщика не совпадает. Установка отменена.'
            break
        fi
        sh -n "$work/install.sh" || { failure='Ошибка синтаксиса установщика. Установка отменена.'; break; }
        got=yes
        break
    fi
done
[ "$got" = yes ] || { report true "$failure"; exit 1; }
echo 'Обновление · [4/6] SHA-256 совпадает. Сохраняю настройки' > /tmp/xray-smart-job-status
sh -n "$SYSTEM/installer.sh" || { report true 'Не удалось проверить установщик для отката.'; exit 1; }
cp "$SYSTEM/installer.sh" "$work/previous.sh"
old_sha=$(sha256sum "$work/previous.sh" | cut -d ' ' -f1)
if XRAY_LUCI_UPDATE=1 XRAY_SMART_UPDATER=1 sh "$work/install.sh" repair-components &&
   [ "$(cat "$ROOT/version")" = "$version" ] &&
   [ "$(sha256sum "$SYSTEM/installer.sh" | cut -d ' ' -f1)" = "$pin" ]; then
    echo "$sequence" > "$ROOT/release-sequence"
    report false "Установлена версия $version · SHA-256 совпадает"
else
    if XRAY_SMART_ROLLBACK=1 XRAY_SMART_UPDATER=1 sh "$work/previous.sh" repair-components &&
       [ "$(sha256sum "$SYSTEM/installer.sh" | cut -d ' ' -f1)" = "$old_sha" ]; then
        echo "$current" > "$ROOT/release-sequence"
        report false 'Ошибка обновления. Возвращён прежний установщик. Проверь службу.'
    else
        report false 'Не удалось подтвердить откат. Проверь службу и запусти диагностику.'
    fi
    exit 1
fi
