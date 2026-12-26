#!/bin/sh
set -eu
umask 077
[ ! -d /tmp/xray-smart-manager-update.lock ] || exit 0
[ ! -d /tmp/xray-smart-web-job.lock ] || [ "${XRAY_DAT_BUTTON:-0}" = 1 ] || exit 0

ROOT=/etc/xray-smart
SYSTEM=/usr/libexec/xray-smart
. "$SYSTEM/runtime.sh"
ASSET=$ROOT/geo
SOURCE=https://raw.githubusercontent.com/runetfreedom/russia-v2ray-rules-dat/release
TEMP=''
LOCK=/tmp/xray-smart-update.lock
selected=${1:-$ROOT/routes.json}
if [ "$#" -eq 0 ] && [ -f "$ROOT/pending-routes.json" ]; then selected=$ROOT/pending-routes.json; fi
log() { echo "$(date '+%F %T') geo: $*" >> "$ROOT/manager.log"; }
phase='Подготовка'
detail=''
check_pid=
monitor_pid=
progress() {
    phase=$1
    printf '%s\n' "$phase" > /tmp/xray-smart-dat-phase || true
}
problem() {
    detail=$*
    log "$phase — $*"
    if [ "${XRAY_DAT_BUTTON:-0}" = 1 ]; then printf '%s — %s\n' "$phase" "$*" > /tmp/xray-smart-geo-message; fi
    exit 1
}
free_kib() { df -Pk "$1" | awk 'END {print $4+0}'; }
dat_budget() {
    awk -v tmp="$(free_kib /tmp)" -v flash="$(free_kib "$ASSET")" \
        -v ram="$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)" 'BEGIN {
        n=(tmp-4096)*1024
        if (ram>0 && (ram-16384)*1024<n) n=(ram-16384)*1024
        if ((flash-4096)*1024<n) n=(flash-4096)*1024
        if (n<0) n=0
        if (n>120000000) n=120000000
        printf "%.0f",n
    }'
}
download_pid=
stage=$ASSET/.incoming
installed=no
committed=no
cleanup() {
    result=$?
    if [ -n "$check_pid" ]; then kill "$check_pid" 2>/dev/null || true; wait "$check_pid" 2>/dev/null || true; fi
    if [ -n "$monitor_pid" ]; then kill "$monitor_pid" 2>/dev/null || true; wait "$monitor_pid" 2>/dev/null || true; fi
    if [ -n "$download_pid" ]; then kill "$download_pid" 2>/dev/null || true; wait "$download_pid" 2>/dev/null || true; fi
    trap - EXIT HUP INT TERM
    set +e
    if [ "$installed" = yes ] && [ "$committed" != yes ]; then
        if smart_geo_recover;then
            [ "$live" != yes ] || XS_RELOAD=1 /etc/init.d/xray-smart restart >/dev/null 2>&1 || true
            log 'Предыдущие DAT и конфиг возвращены.'
        else log 'Откат не завершён. Проверь место и запусти диагностику.';fi
    fi
    if [ "$result" != 0 ]; then
        progress "Ошибка · $phase — ${detail:-проверь журнал управления.}"
    else
        progress ''
    fi
    if [ -d "$stage" ] && [ ! -L "$stage" ]; then
        rm -f "$stage/geosite.dat" "$stage/geoip.dat"
        if [ "$committed" = yes ]; then rm -f "$stage/geosite.old" "$stage/geoip.old"; fi
        rm -rf "$stage/preparing" "$stage/discard"
        rmdir "$stage" 2>/dev/null || true
    fi
    rm -f "$ASSET/geosite.dat.new" "$ASSET/geoip.dat.new" "$ROOT/routes.json.new"
    rm -rf "$TEMP"
    rm -f "$LOCK/owner.$$"; rmdir "$LOCK" 2>/dev/null || true
    exit "$result"
}
[ ! -d /tmp/xray-smart-core.lock ] || { log 'Дождись обновления ядра.'; exit 1; }
[ -d /tmp/xray-smart-restore.lock ] && [ "$#" -eq 0 ] && { log 'Выполняется восстановление бэкапа.'; exit 1; }
mkdir "$LOCK" 2>/dev/null || { log 'Обновление уже идёт.'; exit 1; }
touch "$LOCK/owner.$$" || { rmdir "$LOCK"; exit 1; }
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
progress 'Подготовка'
TEMP=$(mktemp -d /tmp/xray-smart-update.XXXXXX)
mkdir -p "$ASSET"
[ ! -L "$stage" ] || problem 'Проверь каталог подготовки DAT.'
mkdir -p "$stage"
[ ! -d "$stage/recovery" ] || problem 'Нужно восстановление DAT. Перезапусти службу.'
if [ -d "$stage/discard" ];then rm -f "$stage/geosite.old" "$stage/geoip.old";fi
rm -rf "$stage/preparing" "$stage/discard"
[ ! -e "$stage/geosite.old" ] && [ ! -e "$stage/geoip.old" ] || problem 'Остались данные прерванной замены DAT. Требуется проверка.'
rm -f "$stage/geosite.dat" "$stage/geoip.dat"
rm -f "$ASSET/geosite.dat.new" "$ASSET/geoip.dat.new"
ucode "$SYSTEM/routes.uc" normalize "$selected" "$TEMP/routes.json"
mixed=''
for prof in "$ROOT/profile.json" "${XRAY_DAT_PROFILE:-/dev/null}/rules"; do
    if [ -s "$prof" ] && jq -e 'type=="array" and length>0' "$prof" >/dev/null;then mixed=mixed;fi
done
ucode "$SYSTEM/routes.uc" categories "$TEMP/routes.json" "$TEMP/categories.json" "$mixed"
# Retain categories used by the running and parked profiles across nightly updates.
(
    set -- /dev/null
    for f in "$ROOT/profile.json" "$ROOT/saved-subscription.json" "${XRAY_DAT_PROFILE:-/dev/null}/rules" "${XRAY_DAT_PROFILE:-/dev/null}/saved-rules";do
        [ ! -s "$f" ] || set -- "$@" "$f"
    done
    smart_profile_categories "$@"
) > "$TEMP/profile-categories" || problem 'Не удалось прочитать категории подписки.'
# Keep the old selection usable if the import later rolls back.
if [ -n "${XRAY_DAT_PROFILE:-}" ] && [ -d /tmp/xray-smart-restore.lock ] && [ -s "$ROOT/categories.json" ];then
    jq -c --slurpfile old "$ROOT/categories.json" '
        .geosite += ($old[0].geosite // []) | .geoip += ($old[0].geoip // [])' "$TEMP/profile-categories" > "$TEMP/combined"
    mv "$TEMP/combined" "$TEMP/profile-categories"
fi
live=no
smart_running && live=yes
if [ "$live" = no ] && [ -f "$ROOT/enabled" ] && [ "${XRAY_DAT_CHECK:-0}" != 1 ];then problem 'Служба включена, но не отвечает.';fi
rm -f /tmp/xray-smart-dat-offer /tmp/xray-smart-dat-check
changed=no
ports=$(smart_ports)
[ -n "$ports" ] || { log 'Нет VLESS-ключей.'; exit 1; }
# Only compact output is written to /tmp. Full DAT goes through a bounded FIFO.
for kind in geosite geoip; do
    jq -c --arg k "$kind" --slurpfile p "$TEMP/profile-categories" '[(.[$k][],$p[0][$k][])|ascii_upcase]|unique' "$TEMP/categories.json" > "$TEMP/$kind-requested.json"
    progress "Загрузка и обработка $kind.dat"
    budget=$(dat_budget)
    downloaded=no
    for port in $ports; do
        if [ "$port" = 0 ]; then log "Загрузка $kind.dat напрямую"; else log "Загрузка $kind.dat через VLESS №$((port-10840))"; fi
        rm -f "$TEMP/stream"
        mkfifo "$TEMP/stream"
        # Open the FIFO before curl connects, so connection failures also deliver EOF.
        (smart_get "$port" \
            --connect-timeout 8 --max-time 240 --max-filesize 120000000 \
            "$SOURCE/$kind.dat") > "$TEMP/stream" 2> "$TEMP/curl.log" &
        download_pid=$!
        parsed=no
        if ucode "$SYSTEM/geo-compact.uc" "$TEMP/stream" "$TEMP/$kind.dat" \
            "$TEMP/$kind-requested.json" "$TEMP/$kind-catalog.json" "$budget" "$TEMP/$kind-new.json" > "$TEMP/parse.log" 2>&1; then
            parsed=yes
        else
            grep -q "Missing category:" "$TEMP/parse.log" || kill "$download_pid" 2>/dev/null || true
        fi
        fetched=no
        if wait "$download_pid"; then fetched=yes; fi
        download_pid=
        rm -f "$TEMP/stream"
        if [ "$parsed" = yes ] && [ "$fetched" = yes ]; then downloaded=yes; break; fi
        if grep -Eq 'DAT_BUDGET|No space or write error|Cannot close geodata|Cannot save category catalog|Cannot open geodata' "$TEMP/parse.log"; then
            problem "Не удалось записать $kind.dat. Доступно для базы $((budget/1024)) КиБ. Проверь место и сократи выбор категорий. Рабочие базы сохранены."
        fi
        if [ "$fetched" = yes ]; then
            missing=$(sed -n 's/.*Missing category: \([A-Z0-9_!-]*\).*/\1/p' "$TEMP/parse.log" | head -1)
            [ -z "$missing" ] || problem "В $kind.dat отсутствует категория $missing. Проверь маршрутизацию. Рабочие базы сохранены."
            tail -12 "$TEMP/parse.log" >> "$ROOT/manager.log"
        else
            tail -12 "$TEMP/curl.log" >> "$ROOT/manager.log"
        fi
        rm -f "$TEMP/$kind.dat"
    done
    [ "$downloaded" = yes ] || problem "Не удалось загрузить или прочитать $kind.dat. Рабочие базы сохранены."
    # Reuse the same streaming parser for the current compact file. Never publish raw records.
    echo '[]' > "$TEMP/empty.json"
    if [ ! -s "$ASSET/$kind.dat" ]; then
        echo '{}' > "$TEMP/$kind-old.json"
    elif ! ucode "$SYSTEM/geo-compact.uc" "$ASSET/$kind.dat" /dev/null "$TEMP/empty.json" "$TEMP/ignored.json" 120000000 "$TEMP/$kind-old.json" >/dev/null 2>&1; then
        echo 'null' > "$TEMP/$kind-old.json"
    fi
    if ! cmp -s "$TEMP/$kind.dat" "$ASSET/$kind.dat"; then changed=yes; fi
    if [ "${XRAY_DAT_CHECK:-0}" = 1 ];then rm -f "$TEMP/$kind.dat";continue;fi
    if cmp -s "$TEMP/$kind.dat" "$ASSET/$kind.dat"; then
        ln -s "$ASSET/$kind.dat" "$stage/$kind.dat"
    else
        cp "$TEMP/$kind.dat" "$stage/$kind.dat" || problem "Не удалось записать $kind.dat. Проверь место."
        cmp -s "$TEMP/$kind.dat" "$stage/$kind.dat" || problem "Ошибка записи $kind.dat."
    fi
    rm -f "$TEMP/$kind.dat"
done
progress 'Сравнение категорий DAT'
jq -cn --arg stamp "$(date -Iseconds)" --slurpfile routes "$TEMP/routes.json" \
    --slurpfile so "$TEMP/geosite-old.json" --slurpfile sn "$TEMP/geosite-new.json" \
    --slurpfile io "$TEMP/geoip-old.json" --slurpfile inn "$TEMP/geoip-new.json" '
    def group($kind;$old;$new):
        $routes[0] as $r |
        {old:($old|if .==null then null else [.[]] end),new:[$new[]],
         covered:(if $r.fallback=="proxy" or $r.skipFallback==true then (($r[$r.fallback][$kind] // [])|length) else 0 end)};
    {stamp:$stamp,geosite:group("geosite";$so[0];$sn[0]),geoip:group("geoip";$io[0];$inn[0])}' > "$TEMP/comparison" &&
    mv "$TEMP/comparison" /tmp/xray-smart-dat-comparison || log 'Не удалось сохранить сравнение DAT.'
if [ "$changed" = no ] && [ ! -f "$ROOT/pending-routes.json" ]; then
    for kind in geosite geoip;do
        cmp -s "$TEMP/$kind-catalog.json" "$ROOT/$kind-catalog.json" || cp "$TEMP/$kind-catalog.json" "$ROOT/$kind-catalog.json"
    done
    echo current > /tmp/xray-smart-dat-check
    date -Iseconds > "$ROOT/last-geo-check"
    log 'DAT актуальны.'
    exit 0
fi
touch /tmp/xray-smart-dat-offer
date -Iseconds > "$ROOT/last-geo-check"
echo available > /tmp/xray-smart-dat-check
[ "${XRAY_DAT_CHECK:-0}" != 1 ] || exit 0
progress 'Сборка конфигурации'
rm -f "$TEMP/"*-requested.json "$TEMP/parse.log" "$TEMP/curl.log"
if [ -n "${XRAY_DAT_PROFILE:-}" ];then
    XRAY_PROFILE_FILE="$XRAY_DAT_PROFILE/rules" sh "$SYSTEM/installer.sh" candidate "$XRAY_DAT_PROFILE/links" "$TEMP/routes.json" "$stage/" "$TEMP/config.json" || problem 'Не удалось проверить маршруты подписки.'
else
    sh "$SYSTEM/installer.sh" candidate "$ROOT/links.txt" "$TEMP/routes.json" "$stage/" "$TEMP/config.json" || problem 'Не удалось собрать конфигурацию.'
fi
# Sample the validator only. VmHWM may be unavailable for a short-lived process.
sample_peak() {
    peak=0
    while [ -r "/proc/$1/status" ]; do
        while read -r field value rest; do
            if [ "$field" = VmHWM: ]; then
                if [ "$value" -gt "$peak" ]; then
                    peak=$value
                    echo "$peak" > "$TEMP/peak"
                fi
                break
            fi
        done 2>/dev/null < "/proc/$1/status" || break
        sleep 1
    done
}
metrics=''
for attempt in 1 2; do
    available=$(awk '/^MemAvailable:/ {print int($2/1024)}' /proc/meminfo)
    case "$available" in ''|*[!0-9]*) problem 'Не удалось определить доступную ОЗУ.';; esac
    if [ "$attempt" = 1 ]; then
        label='Проверка Xray'
        gc=30
        limit=$((available*65/100))
    else
        label='Экономная проверка Xray'
        gc=12
        limit=$((available*45/100))
        [ "$limit" -lt "$previous" ] || limit=$((previous*7/10))
    fi
    progress "$label · доступно $available МиБ"
    [ "$available" -ge 48 ] || problem 'Мало свободной ОЗУ для проверки. Прежние DAT сохранены.'
    previous=$limit
    rm -f "$TEMP/peak"
    rc=0
    GOMEMLIMIT="${limit}MiB" GOGC="$gc" GOMAXPROCS=1 XRAY_LOCATION_ASSET="$stage" /usr/bin/xray run -test -c "$TEMP/config.json" > "$TEMP/test.log" 2>&1 &
    check_pid=$!
    sample_peak "$check_pid" &
    monitor_pid=$!
    wait "$check_pid" || rc=$?
    check_pid=
    wait "$monitor_pid" || true
    monitor_pid=
    peak=$(cat "$TEMP/peak" 2>/dev/null || true)
    peak_kib=${peak:-0}
    if [ -n "$peak" ]; then peak="$peak КиБ"; else peak='нет замера'; fi
    summary="№$attempt · доступно $available МиБ · GOMEMLIMIT $limit МиБ · пик RSS $peak · код $rc"
    log "$label $summary"
    metrics="${metrics:+$metrics / }$summary"
    printf '%s\n' "$metrics" > /tmp/xray-smart-dat-memory || true
    [ "$rc" != 0 ] || break
    tail -12 "$TEMP/test.log" >> "$ROOT/manager.log"
    if [ "$rc" = 137 ] || grep -Eiq 'out of memory|cannot allocate memory|Killed' "$TEMP/test.log"; then
        if [ "$attempt" = 1 ]; then
            if [ "$peak_kib" -ge "$((available*1024))" ]; then
                problem "Пик Xray $((peak_kib/1024)) МиБ достиг доступной ОЗУ. Повтор пропущен. Прежние DAT сохранены. Подробности в диагностике."
            fi
            progress 'Возможна нехватка ОЗУ · подготовка экономной проверки'
            sleep 2
            continue
        fi
        problem 'Обе проверки прерваны. Возможна нехватка ОЗУ. Прежние DAT сохранены.'
    fi
    problem 'Xray отклонил конфигурацию с новыми DAT. Прежние базы сохранены.'
done
progress 'Установка проверенных DAT'
jq -c --arg path "$ASSET/" '.env.XRAY_LOCATION_ASSET=$path' "$TEMP/config.json" > "$TEMP/ready.json"
mkdir "$stage/preparing"
for item in config.json routes.json categories.json geosite-catalog.json geoip-catalog.json pending-routes.json; do
    [ ! -f "$ROOT/$item" ] || cp -p "$ROOT/$item" "$stage/preparing/$item"
done
for kind in geosite geoip;do
    [ -e "$ASSET/$kind.dat" ] || touch "$stage/preparing/$kind.absent"
done
mv "$stage/preparing" "$stage/recovery"
sync
commit_geo(){
    sync
    mv "$stage/recovery" "$stage/discard"
    committed=yes
}
installed=yes
for kind in geosite geoip; do
    [ ! -L "$stage/$kind.dat" ] || continue
    if [ -f "$ASSET/$kind.dat" ]; then mv "$ASSET/$kind.dat" "$stage/$kind.old"; fi
    mv "$stage/$kind.dat" "$ASSET/$kind.dat"
done
if [ -n "${XRAY_DAT_PROFILE:-}" ];then
    # Activation will independently validate and atomically replace the running config.
    for kind in geosite geoip;do cp "$TEMP/$kind-catalog.json" "$ROOT/$kind-catalog.json";done
    commit_geo
    rm -f /tmp/xray-smart-dat-offer
    echo current > /tmp/xray-smart-dat-check
    date -Iseconds > "$ROOT/last-geo-update"
    exit 0
fi
mv -f "$TEMP/ready.json" /etc/xray-smart/config.json
if [ "$live" = yes ];then
    progress 'Перезапуск Xray'
    XS_RELOAD=1 /etc/init.d/xray-smart restart
    smart_wait && sleep 1 && smart_running || problem 'Xray не запустился с новыми DAT. Запущен откат.'
fi
progress 'Сохранение маршрутов'
# Selection and DAT are committed together after the running config is valid.
cp "$TEMP/routes.json" "$ROOT/routes.json.new"
mv -f "$ROOT/routes.json.new" "$ROOT/routes.json"
cp "$TEMP/categories.json" "$ROOT/categories.json"
for kind in geosite geoip; do cp "$TEMP/$kind-catalog.json" "$ROOT/$kind-catalog.json"; done
rm -f "$ROOT/pending-routes.json"
commit_geo
rm -f /tmp/xray-smart-dat-offer
echo current > /tmp/xray-smart-dat-check
date -Iseconds > "$ROOT/last-geo-update"
if [ "$live" = yes ] && [ ! -d /tmp/xray-smart-restore.lock ]; then
    XRAY_GEO_COMMITTED=1 sh "$SYSTEM/installer.sh" check-nodes || log 'Проверка после DAT отложена или не завершена. Повтор в фоне.'
fi
log 'DAT обновлены. Правила block → direct → proxy применены.'
