#!/bin/sh
set -eu
umask 077
ROOT=/etc/xray-smart
INSTALLER=/usr/libexec/xray-smart/installer.sh
SYSTEM=/usr/libexec/xray-smart
. "$SYSTEM/runtime.sh"
[ "${1:-}" = diagnose ] || smart_rotate_logs
FW=$ROOT/firewall.sh
LINKS=$ROOT/links.txt
case "${1:-}" in
    add-link|set-link|delete-link)
        if smart_profile_active; then
            LINKS=$ROOT/manual-links.txt
            if [ ! -f "$LINKS" ]; then umask 077; : > "$LINKS"; fi
        fi ;;
esac
CONF=/etc/xray-smart/config.json

disable() {
    smart_detach
    rm -f "$ROOT/enabled"
    rm -f "$ROOT/degraded" "/tmp/xray-smart-healthy"
    /etc/init.d/xray-smart disable 2>/dev/null || true
    /etc/init.d/xray-smart stop 2>/dev/null || true
    echo "Перехват и Xray отключены."
}

# Only health.sh may release interception after a confirmed failure of the nodes.
ready_nodes() {
    if XRAY_HEALTH_FORCE=1 sh "$SYSTEM/health.sh";then
        nft list table ip xray_smart >/dev/null 2>&1 || { echo 'Проверь перехват LAN.';return 1; }
        echo 'Xray и перехват LAN включены.'
    elif [ "$?" = 75 ];then
        echo 'Проверка продолжится в фоне.'
    elif [ -f "$ROOT/degraded" ];then
        echo 'Нет доступных узлов. Фоновые проверки продолжатся.'
    else
        echo 'Проверка не завершена. Проверь журнал управления.'
        return 1
    fi
}
enable() {
    [ -s "$LINKS" ] || return 1
    touch "$ROOT/enabled"
    /etc/init.d/xray-smart enable
    if ! smart_running;then
        /etc/init.d/xray-smart start
        smart_wait || { echo 'Xray не запустился. Проверь логи.'; return 1; }
    fi
    ready_nodes
}
restart() {
    [ -f "$ROOT/enabled" ] || { echo 'Сначала включи сервис.'; return 1; }
    XS_RELOAD=1 /etc/init.d/xray-smart restart
    if ! smart_wait; then
        smart_detach
        echo 'Xray не запустился, перехват снят.'
        return 1
    fi
    ready_nodes
}

apply_links() {
    if [ "$LINKS" = "$ROOT/manual-links.txt" ];then
        if [ -s "$1" ];then sh "$INSTALLER" validate-links "$1" || return 1;fi
        chmod 600 "$1" && mv -f "$1" "$LINKS" || return 1
        echo 'Ручные ключи сохранены. Активное подключение не менялось.'
        return 0
    fi
    smart_storage_ready || return 1
    candidate=$1
    if [ -d /tmp/xray-smart-restore.lock ]; then
        echo 'Дождись завершения восстановления бэкапа.' >&2
        rm -f "$candidate"
        return 1
    fi
    if [ -d /tmp/xray-smart-update.lock ]; then
        echo 'Дождись завершения обновления баз.' >&2
        rm -f "$candidate"
        return 1
    fi
    if cmp -s "$candidate" "$LINKS"; then
        rm -f "$candidate"
        echo 'Ссылка не изменилась. Перезапуск не требуется.'
        return 0
    fi
    if ! sh "$INSTALLER" render "$candidate"; then
        rm -f "$candidate"
        echo 'Ссылки не приняты, рабочий конфиг остался прежним.' >&2
        return 1
    fi
    mv -f "$candidate" "$LINKS"
    chmod 600 "$LINKS"
    rm -f /tmp/xray-smart-node-probe-*
    if [ -f "$ROOT/enabled" ]; then
        ready=no
        for attempt in 1 2 3; do
            if smart_running && sh "$INSTALLER" check-nodes "$LINKS"; then ready=yes; break
            elif [ "$?" = 75 ];then echo 'Ключи сохранены. Проверка продолжится в фоне.';return 0;fi
            sleep 2
        done
        if [ "$ready" != yes ]; then
            echo 'Ключи сохранены. Проверка не завершена, повтор в фоне.'
            return 0
        fi
        rm -f "$ROOT/degraded"
        sh "$FW"
    fi
    echo 'Список VLESS-узлов применён.'
}

set_link_file() {
    index=$1
    input=$2
    case "$index" in ''|*[!0-9]*) echo 'Неверный номер ключа.'; return 1 ;; esac
    [ "$index" -ge 1 ] && [ "$index" -le "$(awk 'END{print NR+0}' "$LINKS")" ] || return 1
    [ -f "$input" ] || return 1
    [ "$(wc -c < "$input")" -le 2049 ] || return 1
    link=$(cat "$input")
    [ "${#link}" -le 2048 ] && [ "$(printf "%s" "$link" | wc -l)" -eq 0 ] || return 1
    case "$link" in vless://*) ;; *) echo 'Нужна ссылка vless://'; return 1;; esac
    tmp=$(mktemp /tmp/xray-smart-links.XXXXXX)
    trap 'rm -f "$tmp"' EXIT
    trap 'exit 1' HUP INT TERM
    line_number=1
    while IFS= read -r existing || [ -n "$existing" ]; do
        if [ "$line_number" -eq "$index" ]; then printf '%s\n' "$link"; else printf '%s\n' "$existing"; fi
        line_number=$((line_number+1))
    done < "$LINKS" > "$tmp"
    original=$(sed -n "${index}p" "$LINKS")
    if [ "${original%%#*}" = "${link%%#*}" ] && ! smart_profile_active; then
        chmod 600 "$tmp"
        mv "$tmp" "$LINKS"
        return 0
    fi
    apply_links "$tmp"
}

add_link_file() {
    input=$1
    [ "$(awk 'END{print NR+0}' "$LINKS")" -lt 64 ] || { echo 'Можно добавить не больше 64 ключей.'; return 1; }
    [ -f "$input" ] && [ "$(wc -c < "$input")" -le 2049 ] || return 1
    link=$(cat "$input")
    [ "${#link}" -le 2048 ] && [ "$(printf "%s" "$link" | wc -l)" -eq 0 ] || return 1
    case "$link" in vless://*) ;; *) echo 'Нужна ссылка vless://'; return 1;; esac
    tmp=$(mktemp /tmp/xray-smart-links.XXXXXX)
    trap 'rm -f "$tmp"' EXIT
    trap 'exit 1' HUP INT TERM
    awk '{print}' "$LINKS" > "$tmp"
    printf '%s\n' "$link" >> "$tmp"
    apply_links "$tmp"
}

delete_link() {
    index=$1
    case "$index" in ''|*[!0-9]*) echo 'Неверный номер ключа.'; return 1 ;; esac
    count=$(awk 'END{print NR+0}' "$LINKS")
    [ "$LINKS" = "$ROOT/manual-links.txt" ] || [ "$count" -ge 2 ] || { echo 'Последний ключ удалить нельзя.'; return 1; }
    [ "$index" -ge 1 ] && [ "$index" -le "$count" ] || { echo 'Список изменился. Обнови страницу.';return 1; }
    tmp=$(mktemp /tmp/xray-smart-links.XXXXXX)
    trap 'rm -f "$tmp"' EXIT
    trap 'exit 1' HUP INT TERM
    awk -v n="$index" 'NR!=n {print}' "$LINKS" > "$tmp"
    if [ "$LINKS" = "$ROOT/manual-links.txt" ] && [ "$count" = 1 ];then
        rm -f "$LINKS"
        echo 'Последний сохранённый VLESS удалён. Активный профиль сохранён.'
        return 0
    fi
    apply_links "$tmp"
}

set_categories() {
    source_mode=$(smart_source) || return 1
    smart_storage_ready || return 1
    source=$1
    [ ! -d /tmp/xray-smart-restore.lock ] || { echo 'Идёт восстановление бэкапа.'; return 1; }
    candidate=$(mktemp /tmp/xray-smart-routes.XXXXXX)
    local_check=''
    trap 'rm -f "$candidate"; if [ -n "$local_check" ]; then rm -rf "$local_check"; fi' EXIT
    trap 'exit 1' HUP INT TERM
    if ! ucode "$SYSTEM/routes.uc" normalize "$source" "$candidate"; then rm -f "$candidate"; return 1; fi
    local_check=$(mktemp -d /tmp/xray-smart-local-routes.XXXXXX)
    mixed=''
    if [ "$source_mode" != keys ];then mixed=mixed;fi
    ucode "$SYSTEM/routes.uc" categories "$candidate" "$local_check/categories.json" "$mixed"
    missing=no
    for kind in geosite geoip; do
        jq -c --arg k "$kind" '[.[$k][] | ascii_upcase]' "$local_check/categories.json" > "$local_check/wanted.json"
        if [ "$(jq 'length' "$local_check/wanted.json")" -gt 0 ]; then
            if [ ! -f "$ROOT/geo/$kind.dat" ] || ! ucode "$SYSTEM/geo-compact.uc" \
                "$ROOT/geo/$kind.dat" /dev/null "$local_check/wanted.json" "$local_check/catalog.json" > "$local_check/check.log" 2>&1; then
                missing=yes
            fi
        fi
    done
    rm -rf "$local_check"
    if [ "$missing" = yes ]; then
        mv -f "$candidate" "$ROOT/pending-routes.json"
        echo 'Маршруты сохранены в ожидании DAT. Новых категорий нет в локальной базе: нажми «Обновить DAT» или дождись планового обновления. Пока действуют предыдущие маршруты.'
        return 0
    fi
    if ! sh "$INSTALLER" render "$LINKS" "$candidate"; then
        rm -f "$candidate"
        echo 'Конфиг не прошёл проверку. Прежние маршруты сохранены.'
        return 1
    fi
    mv -f "$candidate" "$ROOT/routes.json"
    ucode "$SYSTEM/routes.uc" categories "$ROOT/routes.json" "$ROOT/categories.json" "$mixed"
    rm -f "$ROOT/pending-routes.json"
    if [ -f "$ROOT/enabled" ]; then sh "$SYSTEM/health.sh" >/dev/null 2>&1 || true; fi
    echo 'Маршруты сохранены и применены без загрузки DAT.'

}

reset_settings() {
    smart_storage_ready
    smart_health_lock || return 1
    trap 'smart_health_unlock' EXIT
    ucode "$SYSTEM/health-settings.uc" defaults > "$ROOT/health-settings.json.new"
    disable
    mv "$ROOT/health-settings.json.new" "$ROOT/health-settings.json"
    cp "$ROOT/default-routes.json" "$ROOT/routes.json"
    : > "$LINKS"
    echo '[]' > "$ROOT/exclusions.json"
    rm -rf /tmp/xray-smart-endpoints
    rm -f /tmp/xray-smart-dat-comparison /tmp/xray-smart-dat-phase /tmp/xray-smart-dat-memory /tmp/xray-smart-dat-check /tmp/xray-smart-dat-offer /tmp/xray-smart-active-node
    rm -f "$ROOT/dns.json" "$ROOT"/import-seed "$ROOT"/subscription.json "$ROOT"/saved-subscription.json "$ROOT"/manual-links.txt "$ROOT"/manual-json.json "$ROOT"/profile.json "$ROOT"/pending-routes.json "$ROOT"/categories.json "$CONF" /tmp/xray-smart-pauses /tmp/xray-smart-sub-* /tmp/xray-smart-node-probe-* /tmp/xray-smart-miss
    smart_detach
    rm -f "$ROOT/backup/before-manager-update.json" "$ROOT/backup/before-manager-update.json.new" "$ROOT/restore-status" /tmp/xray-smart-copy-in /tmp/xray-smart-copy-out /tmp/xray-smart-diagnostic.txt
    rm -rf "$ROOT/.restore-done" "$ROOT/.restore-prep"
    echo 'Настройки сброшены.'
}

if [ -d /tmp/xray-smart-manager-update.lock ] && [ "${XRAY_SMART_UPDATER:-0}" != 1 ]; then
    echo 'Идёт обновление менеджера.'; exit 1
fi
for lock in /tmp/xray-smart-update.lock /tmp/xray-smart-restore.lock /tmp/xray-smart-core.lock; do
    [ ! -d "$lock" ] || { echo 'Дождись завершения текущей операции.'; exit 1; }
done
set_exclusions() {
    smart_storage_ready || { echo 'Не удалось проверить место или свободно менее 1 МиБ.';return 1; }
    tries=0
    while ! smart_health_lock;do
        [ "$tries" -lt 30 ] || { echo 'Проверка узлов занята более 30 секунд.';return 1; }
        tries=$((tries+1));sleep 1
    done
    tmp=''
    trap 'rm -rf "$tmp";smart_health_unlock' EXIT
    tmp=$(mktemp -d /tmp/xray-smart-exclusions.XXXXXX) || { echo 'Нет места в /tmp.';return 1; }
    if ! ucode "$SYSTEM/devices.uc" validate "$1" "$tmp/new" 2>"$tmp/error";then
        reason=$(grep -Eo 'Неверный список устройств|До 64 исключений|Неверное устройство|Проверь адрес VPN|Неверный срок|Нужен MAC, IPv4 или IPv4/CIDR|Неверный IP|Нет места|Имя содержит непечатаемые символы' "$tmp/error" | head -1)
        echo "${reason:-Не удалось проверить список исключений в devices.uc.}"
        return 1
    fi
    cp "$ROOT/exclusions.json" "$tmp/old" || { echo 'Не удалось прочитать старые исключения.';return 1; }
    # Device changes need only the existing endpoint rules. VPN changes require fresh DNS.
    devices_only=0
    if jq -e --slurpfile old "$tmp/old" 'def vpn:map(select(.id|startswith("vpn:"))|[.id,.until])|sort; vpn==($old[0]|vpn)' "$tmp/new" >/dev/null;then
        devices_only=1
    fi
    cp "$tmp/new" "$ROOT/exclusions.json.new" && mv -f "$ROOT/exclusions.json.new" "$ROOT/exclusions.json" || {
        rm -f "$ROOT/exclusions.json.new";echo 'Не удалось записать список исключений.';return 1
    }
    if [ ! -f "$ROOT/enabled" ];then
        echo 'Сохранено. Исключения применятся при включении службы.'
        return 0
    fi
    if ! nft list chain ip xray_smart lan >/dev/null 2>&1 && ! nft list chain ip6 xray_smart lan >/dev/null 2>&1;then
        rm -f /tmp/xray-smart-exclusions-active /tmp/xray-smart-sub-fw /tmp/xray-smart-health-next
        echo 'Сохранено. Перехват сейчас выключен, правила применятся при его запуске.'
        return 0
    fi
    if ! XRAY_EXCLUSIONS_ONLY=$devices_only XRAY_APPLY_EXCLUSIONS=1 sh "$FW" > "$tmp/fw" 2>&1;then
        cp "$tmp/old" "$ROOT/exclusions.json.new" && mv -f "$ROOT/exclusions.json.new" "$ROOT/exclusions.json" || {
            echo 'Ошибка применения и возврата списка. Проверь свободное место.';return 1
        }
        rm -f /tmp/xray-smart-exclusions-active /tmp/xray-smart-sub-fw /tmp/xray-smart-health-next
        reason=$(sed -n 's/^XS_FW: //p' "$tmp/fw" | tail -1)
        echo "${reason:-Ошибка настройки перехвата LAN.} Прежний список восстановлен."
        return 1
    fi
    echo 'Исключения применены. Переподключи уже открытые соединения.'
}

set_health_settings() {
    candidate=$(mktemp /tmp/xray-smart-health-settings.XXXXXX)
    ucode "$SYSTEM/health-settings.uc" validate "$1" "$candidate" || { rm -f "$candidate";return 1; }
    mv "$candidate" "$ROOT/health-settings.json"
    rm -f /tmp/xray-smart-health-next /tmp/xray-smart-reserve-last /tmp/xray-smart-better-node
    echo 'Интервалы и устойчивость переключения сохранены. Перезапуск ядра не нужен.'
}
case "${1:-}" in
    set-exclusions) set_exclusions "$2" ;;
    set-dns)
        jq -ce 'select(type=="object" and (.mode=="custom" or .mode=="default" or .mode=="profile"))' "$2" > "$ROOT/dns.json.new" || { rm -f "$ROOT/dns.json.new";exit 1; }
        trap 'rm -f "$ROOT/dns.json.new"' EXIT
        export XRAY_DNS_FILE="$ROOT/dns.json.new"
        if [ -s "$LINKS" ];then
            if ! sh "$INSTALLER" render "$LINKS" >/dev/null 2>&1;then
                echo 'DNS отклонён. Проверь адреса серверов, формат DNS профиля и наличие DAT. Старые настройки сохранены.'
                exit 1
            fi
        else
            XS_DNS="$(cat "$XRAY_DNS_FILE")" jq -n --argjson profile '[[]]' --argjson count 0 -f "$SYSTEM/profile.jq" >/dev/null || { echo 'Проверь DNS-серверы.';exit 1; }
        fi
        mv "$XRAY_DNS_FILE" "$ROOT/dns.json"
        if [ -f "$ROOT/enabled" ] && smart_running;then
            rm -f /tmp/xray-smart-exclusions-active
            XRAY_HEALTH_FORCE=1 sh "$SYSTEM/health.sh" >/dev/null 2>&1 || { echo 'DNS сохранён. Проверь состояние перехвата LAN.';exit 1; }
        fi
        echo 'Настройки DNS сохранены.' ;;
    set-health-settings) set_health_settings "$2" ;;
    select-link) case "${2:-}" in [1-9]|[1-5][0-9]|6[0-4]) XRAY_SELECT=$2 XRAY_HEALTH_FORCE=1 sh "$SYSTEM/health.sh" ;; *) exit 2 ;; esac ;;
    switch-link) XRAY_MANUAL=1 sh "$SYSTEM/health.sh" ;;
    manager-check) sh "$SYSTEM/github-update.sh" manual ;;
    dat-check) XRAY_DAT_CHECK=1 XRAY_DAT_BUTTON=1 sh "$SYSTEM/geo-update.sh" ;;
    import-backup) [ "$#" -eq 2 ] || exit 2; sh "$SYSTEM/backup.sh" restore "$2"
        if [ -f "$ROOT/enabled" ];then
            XRAY_HEALTH_FORCE=1 sh "$INSTALLER" check-nodes || echo 'Проверка узлов будет повторена в фоне.'
        fi ;;
    enable) enable ;;
    disable) disable ;;
    restart) restart ;;
    diagnose) sh "$SYSTEM/diagnostics.sh" "$1" ;;
    set-link) set_link_file "$2" "$3" ;;
    add-link) add_link_file "$2" ;;
    delete-link) delete_link "$2" ;;
    set-categories|set-routes) set_categories "$2" ;;
    reset-settings) reset_settings ;;
    core-check) sh "$SYSTEM/core.sh" check ;;
    core-update) sh "$SYSTEM/core.sh" update ;;
    update-geo) XRAY_DAT_BUTTON=1 sh "$SYSTEM/geo-update.sh" ;;
    uninstall) sh "$INSTALLER" uninstall ;;
    *) exit 2 ;;
esac
