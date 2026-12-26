#!/bin/sh
set -eu
umask 077
[ ! -d /tmp/xray-smart-manager-update.lock ] || exit 0

ROOT=/etc/xray-smart
SYSTEM=/usr/libexec/xray-smart
. "$SYSTEM/runtime.sh"
LOCK=/tmp/xray-smart-core.lock
status_message() { printf '%s\n' "$*" > "$ROOT/core-update-message"; printf '%s\n' "$*"; }
log() { status_message "$*"; printf '%s core: %s\n' "$(date '+%F %T')" "$*" >> "$ROOT/manager.log"; }
[ ! -d /tmp/xray-smart-update.lock ] && [ ! -d /tmp/xray-smart-restore.lock ] || { log 'Дождись операции с базами или бэкапом.'; exit 1; }
mkdir "$LOCK" 2>/dev/null || { log 'Операция с ядром уже идёт.'; exit 1; }
touch "$LOCK/owner.$$" || { rmdir "$LOCK"; exit 1; }
work=$(mktemp -d /tmp/xray-smart-core.XXXXXX) || { rm -f "$LOCK/owner.$$"; rmdir "$LOCK"; exit 1; }
changed=no; success=no
cleanup() {
    code=$?
    trap - EXIT HUP INT TERM
    set +e
    if [ "$changed" = yes ] && [ "$success" != yes ]; then
        rm -f /tmp/xray-smart-core-version
        if cmp -s "$work/xray.old" /usr/bin/xray;then
            : # No replacement, keep the running process.
        elif cp -p "$work/xray.old" /usr/bin/xray.rollback && mv -f /usr/bin/xray.rollback /usr/bin/xray;then
            touch "$ROOT/core-repair"
            log 'Ядро возвращено. Для согласования с apk нажми «Восстановить пакет».'

            if [ -f "$ROOT/enabled" ];then
                XS_RELOAD=1 /etc/init.d/xray-smart restart >/dev/null 2>&1 && smart_wait ||
                    log 'Прежний бинарник восстановлен, запуск службы не подтверждён. Открой диагностику.'
            fi
        else
            rm -f /usr/bin/xray.rollback
            log 'Ошибка отката ядра. Проверь свободное место и данные для диагностики.'
        fi
    fi
    rm -rf "$work"; rm -f "$LOCK/owner.$$"; rmdir "$LOCK" 2>/dev/null || true
    if [ "$changed" = yes ] && [ -f "$ROOT/enabled" ] && smart_running; then XRAY_HEALTH_FORCE=1 sh "$SYSTEM/health.sh" >/dev/null 2>&1 || true; fi
    exit "$code"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
# Resolve by package name so apk can authenticate the payload against the repository index.
progress(){ printf 'Обновление · %s\n' "$1" > /tmp/xray-smart-job-status; }
apk_error(){
    cat "$work/apk.log"
    if grep -Eiq 'untrusted|signature|BAD archive|BAD checksum|integrity' "$work/apk.log";then
        log 'apk не подтвердил подпись или целостность пакета. Проверь ключи и репозитории OpenWrt.'
    elif grep -Eiq 'no space left|not enough space' "$work/apk.log";then
        log 'Недостаточно места для обновления ядра.'
    else log "$1";fi
    exit 1
}
read_status(){
    installed=$(/usr/bin/xray version | head -n 1)
    [ -n "$installed" ] || return 1
    policy=$(apk policy xray-core) || return 1
    updates=$(apk version -l '<' xray-core) || return 1
    available=false
    printf '%s\n' "$updates" | grep -q '^xray-core-' && available=true
    jq -n --arg installed "$installed" --arg policy "$policy" --argjson update "$available" \
        '{installed:$installed,repository:$policy,update_available:$update}' > "$work/status" || return 1
    mv "$work/status" "$ROOT/core-status.json"
    date -Iseconds > "$ROOT/last-core-check"
}
[ "${1:-check}" != update ] || progress '1/4 · Проверяю репозитории OpenWrt'
smart_apk update > "$work/apk.log" 2>&1 || apk_error 'Индексы OpenWrt недоступны. Ядро не менялось.'
cat "$work/apk.log"
read_status || { log 'Не удалось определить установленную и доступную версии Xray.';exit 1; }
printf '%s\n' "$installed" "$policy"
[ "${1:-check}" = update ] || exit 0
verb=upgrade
if [ "$available" != true ];then
    [ -f "$ROOT/core-repair" ] || { log 'В подключённых репозиториях более новой версии нет.'; exit 0; }
    verb=fix
fi
progress '2/4 · Проверяю план обновления xray-core'
set -- xray-core
if [ "$verb" = upgrade ] && apk upgrade --help 2>&1 | grep -q -- '--preupgrade\[';then set -- --no-preupgrade "$@";fi
apk "$verb" --simulate "$@" > "$work/apk.log" 2>&1 || apk_error 'apk отклонил план обновления ядра. Подробности в данных для диагностики.'
cat "$work/apk.log"
if [ "$verb" = fix ] && ! grep -Eq '^\([0-9]+/[0-9]+\) Reinstalling xray-core ' "$work/apk.log";then
    log 'apk не подтвердил переустановку xray-core. Проверь доступность исходного пакета.'
    exit 1
fi
if grep -E '^\([0-9]+/[0-9]+\)' "$work/apk.log" | grep -Ev ' (Upgrading|Reinstalling) xray-core ' >/dev/null;then
    log 'План apk затрагивает другие пакеты. Обновление остановлено до изменения системы.'
    exit 1
fi
cp -p /usr/bin/xray "$work/xray.old" || { log 'Не удалось сохранить прежнее ядро в /tmp. Проверь свободную память.';exit 1; }
progress '3/4 · Скачиваю и устанавливаю xray-core'
# Keep Xray running for the proxy fallback. Retry only failed downloads before any replacement.
changed=yes
unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY all_proxy NO_PROXY no_proxy
done_apk=no
for via in $(smart_ports);do
    if [ "$via" != 0 ];then
        proxy=http://127.0.0.1:$via
        export HTTP_PROXY=$proxy HTTPS_PROXY=$proxy http_proxy=$proxy https_proxy=$proxy
    fi
    if apk "$verb" "$@" > "$work/apk.log" 2>&1;then done_apk=yes;break;fi
    grep -Eiq 'signature|untrusted|no space left|checksum|integrity' "$work/apk.log" && break
    grep -Eiq 'fetch|download|network|timeout|timed out|connect|temporary error|resolve|unreachable' "$work/apk.log" || break
    cmp -s "$work/xray.old" /usr/bin/xray || break
    [ "$(apk policy xray-core 2>/dev/null)" = "$policy" ] || break
    cat "$work/apk.log"
done
[ "$done_apk" = yes ] || apk_error 'apk не смог обновить Xray. Подробности в данных для диагностики.'
cat "$work/apk.log"
if cmp -s "$work/xray.old" /usr/bin/xray;then
    [ "$verb" != fix ] || { log 'После переустановки файл не изменился. Сверка пакета не подтверждена.';exit 1; }
    changed=no
    read_status || { log 'Не удалось подтвердить обновление в apk.';exit 1; }
    [ "$available" = false ] || { log 'apk оставил прежнее ядро. Проверь ограничения версии и приоритет репозиториев.';exit 1; }
    date -Iseconds > "$ROOT/last-core-update"
    rm -f "$ROOT/core-repair"
    status_message 'Обновлена ревизия пакета. Бинарник не изменился, перезапуск не нужен.'
    exit 0
fi
rm -f /tmp/xray-smart-core-version
progress '4/4 · Проверяю конфигурацию и запуск ядра'
/etc/init.d/xray disable >/dev/null 2>&1 || true
if [ -s "$ROOT/config.json" ];then GOMAXPROCS=1 XRAY_LOCATION_ASSET="$ROOT/geo" /usr/bin/xray run -test -c "$ROOT/config.json";fi
if [ -f "$ROOT/enabled" ]; then
    XS_RELOAD=1 /etc/init.d/xray-smart restart
    smart_wait && sleep 1 && smart_running || { log 'Ядро не запустилось с текущим конфигом.'; exit 1; }
fi
success=yes
date -Iseconds > "$ROOT/last-core-update"
rm -f "$ROOT/core-repair" "$ROOT/core-status.json"
read_status || { log 'Ядро установлено. Нажми «Проверить» для повторного чтения версии.'; exit 0; }
status_message "Обновление завершено: $installed"
