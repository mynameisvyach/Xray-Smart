#!/bin/sh
set -eu
umask 077
ROOT=/etc/xray-smart
SYSTEM=/usr/libexec/xray-smart
. "$SYSTEM/runtime.sh"
CONF=/etc/xray-smart/config.json
say() { printf '%s\n' "$*"; printf '%s backup: %s\n' "$(date '+%F %T')" "$*" >> "$ROOT/manager.log"; }
export_backup() {
    output=${1:--}
    [ -f "$ROOT/links.txt" ] || return 1
    [ -s "$ROOT/links.txt" ] || [ ! -f "$ROOT/enabled" ] || return 1
    [ ! -d /tmp/xray-smart-restore.lock ] && [ ! -d /tmp/xray-smart-update.lock ] || { say 'Дождись завершения операции.' >&2; return 1; }
    [ "$output" = - ] || { echo 'Экспорт доступен только в стандартный вывод. Сохрани файл на ПК.' >&2; return 2; }
    enabled=false
    [ ! -f "$ROOT/enabled" ] || enabled=true
    backup_routes=$ROOT/routes.json
    [ ! -f "$ROOT/pending-routes.json" ] || backup_routes=$ROOT/pending-routes.json
    [ -f "$ROOT/exclusions.json" ] || echo '[]' > "$ROOT/exclusions.json"
    [ -f "$ROOT/health-settings.json" ] || ucode "$SYSTEM/health-settings.uc" defaults > "$ROOT/health-settings.json"
    profilefile="$ROOT/profile.json"
    [ -s "$profilefile" ] || profilefile=/dev/null
    metafile=/dev/null
    savedfile=/dev/null
    jsonfile=/dev/null
    [ ! -s "$ROOT/manual-json.json" ] || jsonfile=$ROOT/manual-json.json
    manualfile=/dev/null
    [ ! -s "$ROOT/subscription.json" ] || metafile=$ROOT/subscription.json
    [ ! -s "$ROOT/saved-subscription.json" ] || savedfile=$ROOT/saved-subscription.json
    [ ! -s "$ROOT/manual-links.txt" ] || manualfile=$ROOT/manual-links.txt
    dnsfile=$ROOT/dns.json
    [ -s "$dnsfile" ] || dnsfile=/dev/null
    seedfile=/dev/null
    [ ! -s "$ROOT/import-seed" ] || seedfile=$ROOT/import-seed
    jq -cn --rawfile seed "$seedfile" --slurpfile net "$dnsfile" --slurpfile profile "$profilefile" --slurpfile health "$ROOT/health-settings.json" --slurpfile exclusions "$ROOT/exclusions.json" --rawfile links "$ROOT/links.txt" --slurpfile routes "$backup_routes" \
        --slurpfile library "$jsonfile" --slurpfile sub "$metafile" --slurpfile saved "$savedfile" --rawfile manual "$manualfile" \
        --arg date "$(date -Iseconds)" --argjson enabled "$enabled" '
        def links: split("\n")|map(select(length>0));
        {format:"xray-smart-backup",version:3,profile:($profile[0] // []),created_at:$date,settings:{enabled:$enabled},links:($links|links),routes:$routes[0],exclusions:$exclusions[0],health_settings:$health[0],dns:($net[0] // {}),
         subscription:($sub[0] // null),saved_subscription:($saved[0] // null),manual_links:($manual|links),manual_json:[($library[0] // [])[]|select(.profile!=$profile[0] or .links!=($links|links))]}
        + (if $seed!="" then {import_seed:$seed} else {} end)'
}
restore_backup() {
    smart_storage_ready || return 1
    source=$1
    limit=2097152
    [ -s "$source" ] && [ "$(wc -c < "$source")" -le "$limit" ] || { say 'Бэкап пустой или превышает допустимый размер.'; return 1; }
    jq -e 'type=="object" and .format=="xray-smart-backup" and (.version==1 or .version==2 or .version==3) and
        (.settings.enabled|type=="boolean") and ((.links|length)>0 or (.settings.enabled==false and (.profile // [])==[] and .subscription==null and .saved_subscription==null and (.manual_links // [])==[] and (.manual_json // [])==[])) and
        (.links|type=="array" and length<=64 and all(.[];
        type=="string" and length<=2048 and startswith("vless://") and (contains("\n")|not) and (contains("\r")|not)))' "$source" >/dev/null || return 1
    [ ! -d /tmp/xray-smart-update.lock ] && [ ! -d /tmp/xray-smart-core.lock ] || { say 'Дождись текущего обновления.'; return 1; }
    mkdir /tmp/xray-smart-restore.lock 2>/dev/null || { say 'Восстановление уже идёт.'; return 1; }
    work=$(mktemp -d /tmp/xray-smart-restore.XXXXXX) || { rmdir /tmp/xray-smart-restore.lock; exit 1; }
    changed=no; success=no
    finish() {
        result=$?
        trap - EXIT HUP INT TERM
        set +e
        recover=no
        if [ "$changed" = yes ] && [ "$success" != yes ];then
            smart_detach
            if smart_import_recover;then
                if [ -f "$ROOT/enabled" ];then
                    /etc/init.d/xray-smart enable
                    XS_RELOAD=1 /etc/init.d/xray-smart restart && smart_wait && recover=yes
                else
                    /etc/init.d/xray-smart stop
                    /etc/init.d/xray-smart disable
                fi
            else
                echo 'Откат импорта не завершён. Проверь свободное место.' > "$ROOT/restore-status"
            fi
        fi
        rm -rf "$work" "$ROOT/.restore-prep"
        rm -f /tmp/xray-smart-restore.lock/owner.$$
        rmdir /tmp/xray-smart-restore.lock 2>/dev/null
        if [ "$recover" = yes ];then sh "$SYSTEM/installer.sh" check-nodes;fi
        exit "$result"
    }
    trap finish EXIT
    touch /tmp/xray-smart-restore.lock/owner.$$
    [ ! -d "$ROOT/.restore-pending" ] || return 1
    trap 'exit 1' HUP INT TERM
    jq -ce '.dns // {} | select(type=="object" and (tostring|length)<=6144)' "$source" > "$work/dns.json"
    export XRAY_DNS_FILE="$work/dns.json"
    jq -r '.links[]' "$source" > "$work/links.txt"
    jq '.routes // .categories' "$source" > "$work/selection.json"
    ucode "$SYSTEM/routes.uc" normalize "$work/selection.json" "$work/routes.json"
    jq '.exclusions // []' "$source" > "$work/exclusions-input.json"
    ucode "$SYSTEM/devices.uc" validate "$work/exclusions-input.json" "$work/exclusions.json"
    jq '.health_settings // {}' "$source" > "$work/health-input.json"
    ucode "$SYSTEM/health-settings.uc" validate "$work/health-input.json" "$work/health-settings.json"
    enabled=$(jq -r '.settings.enabled' "$source")
    mkdir -p "$ROOT/geo"
    # Validate all sources before acquiring missing assets or changing service state.
    mixed=''
    if jq -e '.subscription!=null or ((.profile // [])|length>0)' "$source" >/dev/null;then mixed=mixed;fi
    ucode "$SYSTEM/routes.uc" categories "$work/routes.json" "$work/categories.json" "$mixed"
    jq -c 'if .subscription!=null and ((.profile // [])==[]) then [{defaultSlot:1,strategy:"AsIs"}] else .profile // [] end' "$source" > "$work/profile.json"
    if [ -s "$work/links.txt" ];then
        XRAY_PROFILE_FILE=$work/profile.json sh "$SYSTEM/installer.sh" candidate "$work/links.txt" "$work/routes.json" "$ROOT/geo/" "$work/bootstrap.json" no
    else
        XS_DNS="$(cat "$work/dns.json")" jq -n --argjson profile '[[]]' --argjson count 0 -f "$SYSTEM/profile.jq" >/dev/null
    fi
    jq -ce '
        def clean: type=="string" and (explode|all(.[];.>=32 and .!=127));
        def field: clean and length<=80 and (explode|all(.[];.<=126 and .!=34 and .!=92));
        def meta:
            if type!="object" then error("subscription metadata")
            elif .url==null or .url=="" then {name:(.name // "Из бэкапа"),hwid:false}
            else
                select((.url|type=="string" and startswith("https://") and length<=4096 and
                        (explode|all(.[];.>=33 and .<=126 and .!=34 and .!=92 and .!=35)) and
                        (split("/")[2]|length>0 and (contains("@")|not))) and
                    ((.userAgent // "")|clean and length<=256 and (explode|all(.[];.<=126))) and
                    ((.choices // [])|type=="array") and
                    (.device==null or (.device|type=="object" and
                        (.id=="" or (.id|type=="string" and length>=10 and length<=64 and
                        (explode|all(.[];(.>=48 and .<=57) or (.>=65 and .<=90) or (.>=97 and .<=122) or .==45 or .==61)))) and
                        ((.model // "")|field) and ((.os // "")|field) and ((.version // "")|field)))) |
                {name,url,userAgent:(.userAgent // ""),choices:(.choices // []),hwid:(.hwid==true)}
                + (if .device then {device} else {} end)
                + (if .lanEntry then {lanEntry} else {} end)
                + (if .skipped then {skipped} else {} end)
            end;
        (.saved_subscription // null) as $saved |
        {active:(if .subscription!=null then (.subscription|meta) else null end),
         saved:(if $saved==null then null else {links:$saved.links,profile:$saved.profile,meta:($saved.meta|meta)} end),
         manual:(.manual_links // [])} |
        def list: type=="array" and length<=64 and all(.[];type=="string" and length<=2048 and startswith("vless://") and (contains("\n")|not) and (contains("\r")|not));
        select((.manual|list) and (.saved==null or ((.saved.links|list and length>0) and (.saved.profile|type=="array"))) and
               (.active==null or .saved==null))' "$source" > "$work/sources"
    jq -r '.manual[]' "$work/sources" > "$work/manual-links.txt"
    if [ -s "$work/manual-links.txt" ];then sh "$SYSTEM/installer.sh" validate-links "$work/manual-links.txt"; fi
    if jq -e '.active!=null' "$work/sources" >/dev/null;then
        jq -c '.active' "$work/sources" > "$work/subscription.json"
    fi
    saved_rules=/dev/null
    if jq -e '.saved!=null' "$work/sources" >/dev/null;then
        jq -c '.saved' "$work/sources" > "$work/saved-subscription.json"
        jq -r '.saved.links[]' "$work/sources" > "$work/saved-links"
        jq -c '.saved.profile' "$work/sources" > "$work/saved-rules"
        saved_rules=$work/saved-rules
        XRAY_PROFILE_FILE=$work/saved-rules sh "$SYSTEM/installer.sh" candidate "$work/saved-links" "$work/routes.json" "$ROOT/geo/" "$work/saved-config" no
    fi
    jq -ce '. as $backup | (.manual_json // []) |
        if $backup.profile[0].manualJSON==true then
            . + [{name:$backup.profile[0].name,profile:$backup.profile,links:$backup.links}]
        else . end |
        select(type=="array" and (map(.name)|length==(unique|length)) and all(.[];
        (.name|type=="string" and length>0 and length<=96) and
        (.links|type=="array" and length>0 and length<=64 and all(.[];type=="string" and length<=2048 and startswith("vless://") and (contains("\n")|not) and (contains("\r")|not))) and
        (.name==.profile[0].name and (.profile|type=="array" and .[0].manualJSON==true))))' "$source" > "$work/manual-json.json"
    [ "$(wc -c < "$work/manual-json.json")" -le 98304 ] || return 1
    if jq -e 'has("import_seed")' "$source" >/dev/null;then
        jq -jer '.import_seed | select(type=="string" and (rtrimstr("\n")|length==36) and
            (rtrimstr("\n")|explode|all(.[];(.>=48 and .<=57) or (.>=97 and .<=102) or .==45)))' "$source" > "$work/import-seed"
    fi
    smart_profile_categories "$work/profile.json" "$saved_rules" > "$work/needed"
    for kind in geosite geoip; do
        [ -s "$work/links.txt" ] || break
        jq -c --arg k "$kind" --slurpfile p "$work/needed" '[(.[$k][],$p[0][$k][])|ascii_upcase]|unique' "$work/categories.json" > "$work/wanted.json"
        [ "$(jq length "$work/wanted.json")" -gt 0 ] || continue
        if [ -s "$ROOT/geo/$kind.dat" ] && ucode "$SYSTEM/geo-compact.uc" "$ROOT/geo/$kind.dat" /dev/null "$work/wanted.json" "$work/catalog.json" >/dev/null 2>&1;then continue;fi
        cp "$work/profile.json" "$work/rules"
        cp "$work/links.txt" "$work/links"
        XRAY_DAT_BUTTON=1 XRAY_DAT_PROFILE="$work" sh "$SYSTEM/geo-update.sh" "$work/routes.json" || {
            say 'Не удалось подготовить DAT для импорта. Проверь доступ к базам и повтори импорт.'
            return 1
        }
        break
    done
    if [ -s "$work/links.txt" ];then
        XRAY_LOCATION_ASSET="$ROOT/geo" /usr/bin/xray run -test -c "$work/bootstrap.json"
    fi
    rm -rf "$ROOT/.restore-prep" "$ROOT/.restore-done"
    mkdir -m 700 "$ROOT/.restore-prep"
    for name in $smart_import_files;do
        [ ! -f "$ROOT/$name" ] || cp -p "$ROOT/$name" "$ROOT/.restore-prep/$name"
    done
    # Keep room to replay the largest old file, even if a later write fails.
    available=$(df -Pk "$ROOT" | awk 'END{print $4+0}')
    reserve=$(du -sk "$ROOT/.restore-prep" | awk '{print $1+0}')
    required=$(du -sk "$work" | awk '{print $1+0}')
    [ "$available" -gt $((reserve+required+128)) ] || { say 'Не хватает места для импорта с откатом.';return 1; }
    touch "$ROOT/.restore-prep/ready"
    smart_storage_ready || return 1
    sync
    mv "$ROOT/.restore-prep" "$ROOT/.restore-pending"
    sync
    changed=yes
    smart_detach
    cp "$work/dns.json" "$ROOT/dns.json"
    cp "$work/health-settings.json" "$ROOT/health-settings.json"
    cp "$work/exclusions.json" "$ROOT/exclusions.json"
    cp "$work/profile.json" "$ROOT/profile.json"
    for file in import-seed subscription.json saved-subscription.json manual-links.txt manual-json.json; do
        rm -f "$ROOT/$file"
        [ ! -s "$work/$file" ] || cp "$work/$file" "$ROOT/$file"
    done
    rm -f /tmp/xray-smart-sub-list /tmp/xray-smart-sub-status /tmp/xray-smart-sub-preview /tmp/xray-smart-sub-report
    rm -f /tmp/xray-smart-pauses /tmp/xray-smart-miss
    cp "$work/links.txt" "$ROOT/links.txt"
    cp "$work/routes.json" "$ROOT/routes.json"
    cp "$work/categories.json" "$ROOT/categories.json"
    rm -f "$ROOT/pending-routes.json" "/tmp/xray-smart-healthy" /tmp/xray-smart-node-probe-*
    if [ -s "$work/links.txt" ];then cp "$work/bootstrap.json" "$CONF";else rm -f "$CONF";fi
    if [ "$enabled" = true ]; then
        touch "$ROOT/enabled" "$ROOT/degraded"
        /etc/init.d/xray-smart enable
        XS_RELOAD=1 /etc/init.d/xray-smart restart
        smart_wait || return 1
    else
        rm -f "$ROOT/enabled" "$ROOT/degraded"
        /etc/init.d/xray-smart stop
        /etc/init.d/xray-smart disable
    fi
    smart_import_commit || return 1
    success=yes
    echo 'Бэкап восстановлен: ключи, три группы маршрутов и состояние сервиса.' > "$ROOT/restore-status"
    echo 'Копия Xray Smart восстановлена.'
}
case "${1:-}" in
    export) export_backup "${2:--}" ;;
    restore) [ "$#" -eq 2 ] || exit 2; restore_backup "$2" ;;
    *) exit 2 ;;
esac
