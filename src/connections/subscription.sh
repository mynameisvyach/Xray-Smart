#!/bin/sh
set -eu
umask 077
ROOT=/etc/xray-smart
SYSTEM=/usr/libexec/xray-smart
. "$SYSTEM/runtime.sh"
mode=$1
input=${2:-/tmp/xray-smart-web-payload}
meta=$ROOT/subscription.json
saved=$ROOT/saved-subscription.json
manual=$ROOT/manual-links.txt
catalog=$ROOT/manual-json.json
source_files='pending-routes.json manual-json.json links.txt subscription.json profile.json config.json saved-subscription.json manual-links.txt'
list=/tmp/xray-smart-sub-list
preview=/tmp/xray-smart-sub-preview
cooldown=/tmp/xray-smart-sub-cooldown
state=/tmp/xray-smart-sub-status
if [ "$mode" = daily ]; then
    [ -s "$meta" ] && [ -f "$ROOT/enabled" ] && jq -e '(.url|type)=="string"' "$meta" >/dev/null || exit 0
    mkdir /tmp/xray-smart-web-job.lock 2>/dev/null || exit 0
fi
work=''
held=no
changing=no
release_health(){
    if [ "$held" = yes ];then smart_health_unlock;held=no;fi
}
finish(){
    rc=$?
    trap - EXIT HUP INT TERM
    set +e
    if [ "$changing" = yes ];then
        if [ "${started:-no}" = yes ];then
            rm -f "$ROOT/enabled"
            /etc/init.d/xray-smart stop
            /etc/init.d/xray-smart disable
        fi
        restart_old=yes
        if cmp -s "$work/old/config.json" "$ROOT/config.json" && smart_running; then restart_old=no; fi
        for f in $source_files;do
            if [ -f "$work/old/$f" ];then cp -p "$work/old/$f" "$ROOT/$f";else rm -f "$ROOT/$f";fi
        done
        if [ -f "$ROOT/enabled" ] && [ "$restart_old" = yes ];then XS_RELOAD=1 /etc/init.d/xray-smart restart >/dev/null 2>&1;fi
    fi
    release_health
    rm -rf "$work"
    if [ "$mode" = daily ]; then rm -f /tmp/xray-smart-web-job.lock/owner.$$; rmdir /tmp/xray-smart-web-job.lock 2>/dev/null || true; fi
    exit "$rc"
}
trap finish EXIT
if [ "$mode" = daily ];then touch /tmp/xray-smart-web-job.lock/owner.$$;fi
trap 'exit 1' INT TERM HUP
work=$(mktemp -d /tmp/xray-smart-sub.XXXXXX)
note(){ printf '%s\n' "$1" > "$work/message"; mv "$work/message" "$state"; echo "$1"; }
stop(){ note "$1";if [ "$mode" = daily ];then echo "$(date -Iseconds) Подписка · $1" >> "$ROOT/manager.log";fi;exit 1; }
for lock in update restore core manager-update;do
    [ ! -d "/tmp/xray-smart-$lock.lock" ] || stop 'Дождись завершения текущей операции.'
done
begin_change(){
    tries=0
    while ! smart_health_lock; do
        [ "$tries" -lt 15 ] || stop 'Проверка узлов занята. Повтори позже.'
        sleep 1;tries=$((tries+1))
    done
    held=yes
    [ ! -d /tmp/xray-smart-update.lock ] || stop 'Дождись обновления DAT.'
    mkdir "$work/old"
    for f in $source_files;do
        [ ! -f "$ROOT/$f" ] || cp -p "$ROOT/$f" "$work/old/$f"
    done
    changing=yes
}
has_profile(){ smart_profile_active; }
# Never expose raw core or jq messages: these can include credentials.
source_problem(){
    rule=$(sed -n 's/^jq:.*: XS_RULE_\([0-9]\{1,3\}\)$/\1/p' "$work/check" | head -n1)
    rc=$(sed -n 's/^XRAY_TEST_RC=\([0-9]\{1,3\}\)$/\1/p' "$work/check" | head -n1)
    if [ -n "$rule" ]; then why="недопустимые условия правила №$rule после обработки"
    elif grep -q 'XS_RULE_LIMIT' "$work/check"; then why='больше 512 правил'
    elif grep -q 'XS_GROUPS' "$work/check"; then why='ошибка цепочки балансировщиков'
    elif grep -q 'Xray не запустился' "$work/check"; then why='служба не запустилась после проверки'
    elif grep -qi 'no space left' "$work/check"; then why='закончилось место'
    elif [ "$rc" = 137 ] || grep -Eqi 'out of memory|cannot allocate memory|Killed' "$work/check"; then why='проверка прервана, проверь свободную память'
    elif [ -n "$rc" ]; then
        why="ядро отклонило конфигурацию (код $rc)"
        for field in vnext shortId publicKey fingerprint serverName UUID realitySettings flow leastLoad maxRTT baselines balancer observatory geoip geosite regexp domain port routing outbound inbound; do
            if grep -iFq "$field" "$work/check"; then why="$why · $field"; break; fi
        done
        node=$(sed -n 's/.*with tag proxy-ru\([0-9][0-9]\).*/\1/p' "$work/check" | head -n1)
        if [ -n "$node" ]; then why="$why · узел №$node"; fi
    elif grep -q 'profile.jq\|: profile$' "$work/check"; then why='ошибка сборки маршрутов профиля'
    elif grep -q 'jq:' "$work/check"; then why='ошибка сборки JSON'
    else why='не удалось собрать или записать конфигурацию'; fi
    version=$(/usr/bin/xray version 2>/dev/null | sed -n '1s/^Xray \([0-9.]*\) .*/\1/p' | cut -c1-24)
    stop "Xray ${version:-—} · $why. Прежний источник сохранён."
}
prepare_source(){
    XRAY_PROFILE_FILE=$work/rules sh "$SYSTEM/installer.sh" render "$work/links" > "$work/check" 2>&1 || source_problem
    mv "$work/links" "$ROOT/links.txt"
}
prepare_profile_data(){
    smart_profile_categories "$work/rules" > "$work/geo-needed" || stop 'Ошибка в названии категории профиля.'
    if jq -e '.[0].manualJSON==true' "$work/rules" >/dev/null && [ -f "$ROOT/routes.json" ];then
        jq -c --slurpfile routes "$ROOT/routes.json" 'reduce ["geosite","geoip"][] as $k (.;
           .[$k]=([.[$k][],($routes[0]|.block,.direct,.proxy|.[$k][]?)]|unique))' "$work/geo-needed" > "$work/all-needed"
        mv "$work/all-needed" "$work/geo-needed"
    fi
    for kind in geosite geoip;do
        jq -c --arg k "$kind" '[.[$k][]|ascii_upcase]' "$work/geo-needed" > "$work/geo-wanted"
        [ "$(jq length "$work/geo-wanted")" -gt 0 ] || continue
        if [ -s "$ROOT/geo/$kind.dat" ] && ucode "$SYSTEM/geo-compact.uc" "$ROOT/geo/$kind.dat" /dev/null "$work/geo-wanted" "$work/geo-found" >/dev/null 2>&1;then continue;fi
        note 'Подготовка DAT для выбранного профиля…'
        rm -f /tmp/xray-smart-geo-message
        XRAY_DAT_BUTTON=1 XRAY_DAT_PROFILE="$work" sh "$SYSTEM/geo-update.sh" > "$work/geo-log" 2>&1 ||
            stop "Для профиля нужны DAT. $(head -c 380 /tmp/xray-smart-geo-message 2>/dev/null || echo 'Проверь базы и наличие категорий.')"
        break
    done
}
is_json(){ [ "$(smart_source)" = json ]; }
save_subscription(){
    jq -cn --rawfile links "$ROOT/links.txt" \
        --slurpfile profile "$(test -s "$ROOT/profile.json" && echo "$ROOT/profile.json" || echo /dev/null)" \
        --slurpfile meta "$(test -s "$meta" && echo "$meta" || echo /dev/null)" '
        {links:($links|split("\n")|map(select(length>0))),profile:($profile[0] // []),meta:($meta[0] // {})}' > "$work/saved"
}
json_activate(){
    jq -ce 'select(.[0].manualJSON==true)' "$work/rules" >/dev/null || stop 'Неверный профиль JSON.'
    prepare_profile_data
    smart_storage_ready || stop 'Не хватает места.'
    begin_change
    if ! has_profile; then
        if [ -s "$ROOT/links.txt" ];then cp "$ROOT/links.txt" "$manual";fi
    elif ! is_json; then save_subscription; mv "$work/saved" "$saved"; fi
    prepare_source
    mv "$work/rules" "$ROOT/profile.json"
    rm -f "$meta"
    if [ -s "$work/library" ];then mv "$work/library" "$catalog";fi
    complete_change 'Ключ включён. Работают правила роутера и JSON.'
    exit 0
}
public_options(){
    jq -c '[.[]|{name,complex,group,issue,reason,skipped,guarded,directReserve,entries:(.entries|select(type=="array" and length>0) // null),count:(.links|length),rules:(.rules|length)} | with_entries(select(.value!=null and .value!=false))]' "$work/options" > "$work/public"
    [ "$(wc -c < "$work/public")" -le 48000 ] || stop 'Слишком большой список профилей.'
}
activate_subscription(){
    prepare_profile_data
    smart_storage_ready || stop 'Не хватает места.'
    begin_change
    if ! has_profile && [ -f "$ROOT/links.txt" ]; then cp "$ROOT/links.txt" "$manual"; fi
    if jq -e '.==[]' "$work/rules" >/dev/null; then echo '[{"defaultSlot":1,"strategy":"AsIs"}]' > "$work/rules"; fi
    prepare_source
    mv "$work/rules" "$ROOT/profile.json"
    mv "$work/meta" "$meta"
    rm -f "$saved"
}
complete_change(){
    # Keep the rollback snapshot until an explicitly selected VLESS passes HTTPS.
    case "$mode" in sub-apply|sub-json|sub-vless) allow_start=yes ;; *) allow_start=no ;; esac
    release_health
    rm -f /tmp/xray-smart-scan /tmp/xray-smart-pauses /tmp/xray-smart-miss /tmp/xray-smart-node-probe-* /tmp/xray-smart-health-next /tmp/xray-smart-reserve-last /tmp/xray-smart-better-node "$list" "$preview"
    if [ "$allow_start" = yes ] && [ ! -f "$ROOT/enabled" ] && [ -f "$input" ] && jq -e '.connect==true' "$input" >/dev/null;then
        touch "$ROOT/enabled"
        if ! /etc/init.d/xray-smart enable || ! /etc/init.d/xray-smart start || ! smart_wait;then
            rm -f "$ROOT/enabled"
            /etc/init.d/xray-smart stop || true
            /etc/init.d/xray-smart disable || true
            stop 'Служба не запустилась. Проверь диагностику.'
        fi
        started=yes
    fi
    if [ -f "$ROOT/enabled" ];then
        if ! XRAY_SELECT=${manual_target:-0} XRAY_HEALTH_FORCE=1 sh "$SYSTEM/health.sh" >/dev/null 2>&1;then
            if [ "${manual_target:-0}" != 0 ];then stop 'Выбранный ключ не прошёл проверку. Возвращаю прежнее подключение.';fi
            changing=no
            note "$1 Проверь доступность узлов и перехват LAN."
            exit 0
        fi
    fi
    changing=no
    note "$1"
}
case "$mode" in
    sub-vless)
        smart_storage_ready || stop 'Не хватает места.'
        begin_change
        previous=$ROOT/links.txt
        if has_profile;then
            previous=$manual
            if ! is_json;then save_subscription;mv "$work/saved" "$saved";fi
        fi
        : > "$work/links"
        if [ -s "$previous" ];then awk 'NF{print}' "$previous" > "$work/links";fi
        jq -er '.link | select(type=="string" and startswith("vless://") and length<=2048 and (explode|all(.[];.>=32 and .!=127)))' "$input" >> "$work/links" || stop 'Проверь VLESS-ссылку.'
        manual_target=$(awk 'END{print NR}' "$work/links")
        [ "$manual_target" -le 64 ] || stop 'До 64 ручных ключей.'
        echo '[]' > "$work/rules"
        prepare_source
        rm -f "$manual" "$meta" "$ROOT/profile.json"
        complete_change 'VLESS добавлен и выбран.'
        exit 0 ;;
    daily|sub-refresh)
        [ -s "$meta" ] || stop 'Сначала включи источник «Подписка».'
        input=$meta ;;
    sub-list|sub-apply|sub-import)
        if jq -e '.url==""' "$input" >/dev/null;then
            if [ "$mode" = sub-import ] || jq -e '.extract==true' "$input" >/dev/null;then stop 'Введи ссылку для импорта.';fi
            previous=$meta
            if [ ! -s "$meta" ] && [ -s "$saved" ];then
                jq -c '.meta' "$saved" > "$work/previous"
                previous=$work/previous
            fi
            [ -s "$previous" ] || stop 'Введи ссылку подписки.'
            jq -ce --slurpfile previous "$previous" '
                .url=$previous[0].url |
                .userAgent=(.userAgent // $previous[0].userAgent // "") |
                if .useSavedDevice==true then
                    .device.id=($previous[0].device.id // empty)
                else . end
            ' "$input" > "$work/request" || stop 'Загрузи параметры устройства заново.'
            input=$work/request
        elif jq -e '.useSavedDevice==true' "$input" >/dev/null; then
            stop 'Сохранённые данные устройства доступны только для прежней подписки.'
        fi ;;
    sub-json-use|sub-json-rename|sub-json-delete)
        [ -s "$catalog" ] || stop 'Нет сохранённых JSON.'
        jq -ce --slurpfile req "$input" '[.[]|select(.name==$req[0].name)]|select(length==1)|.[0]' "$catalog" > "$work/item" || stop 'Профиль не найден.'
        if [ "$mode" = sub-json-rename ];then
            jq -ce --slurpfile req "$input" '
              $req[0].newName as $n | select($n|type=="string" and length>0 and length<=96 and (explode|all(.[];.>=32 and .!=127))) |
              select(all(.[];.name!=$n)) |
              map(if .name==$req[0].name then .name=$n | .profile[0].name=$n else . end)' "$catalog" > "$work/library" || stop 'Проверь название. Возможно, оно уже занято.'
            [ "$(wc -c < "$work/library")" -le 98304 ] || stop 'Сократи название.'
            begin_change
            if is_json && jq -e --slurpfile req "$input" '.[0].name==$req[0].name' "$ROOT/profile.json" >/dev/null;then
                jq -c --slurpfile req "$input" '.[0].name=$req[0].newName' "$ROOT/profile.json" > "$work/renamed"
                mv "$work/renamed" "$ROOT/profile.json"
            fi
            mv "$work/library" "$catalog"
            changing=no
            note 'Ключ переименован.'
            exit 0
        fi
        if [ "$mode" = sub-json-delete ];then
            if is_json && jq -e --slurpfile req "$input" '.[0].name==$req[0].name' "$ROOT/profile.json" >/dev/null;then stop 'Сначала включи другой ключ.';fi
            jq -c --slurpfile req "$input" 'map(select(.name!=$req[0].name))' "$catalog" > "$work/library"
            mv "$work/library" "$catalog"
            note 'JSON удалён.'
            exit 0
        fi
        jq -r '.links[]' "$work/item" > "$work/links"
        jq -ce '.profile|select(.[0].manualJSON==true)' "$work/item" > "$work/rules" || stop 'Неверный профиль.'
        json_activate ;;
    sub-json) : ;;
    sub-use)
        [ -s "$saved" ] && { ! has_profile || is_json; } || stop 'Нет сохранённого профиля подписки.'
        jq -r '.links[]' "$saved" > "$work/links"
        jq -c '.profile' "$saved" > "$work/rules"
        jq -c '.meta' "$saved" > "$work/meta"
        activate_subscription
        complete_change 'Используется сохранённый профиль подписки.'
        exit 0 ;;
    sub-manual|sub-forget)
        if [ "$mode" = sub-manual ] && [ -s "$input" ] && jq -e '.target!=null' "$input" >/dev/null;then
            manual_target=$(jq -er '.target|select(type=="number" and .==floor and .>=1 and .<=64)' "$input") || stop 'Проверь номер ключа.'
            [ -s "$manual" ] && [ "$manual_target" -le "$(wc -l < "$manual")" ] || stop 'Обнови список ключей.'
            [ -f "$ROOT/enabled" ] && smart_running || stop 'Сначала включи службу.'
        fi
        if ! has_profile || { is_json && [ "$mode" = sub-forget ]; }; then
            [ "$mode" = sub-forget ] || stop 'Ручной список уже используется.'
            rm -f "$saved" "$list" "$preview"
            note 'Сохранённая подписка удалена.'
            exit 0
        fi
        smart_storage_ready || stop 'Не хватает места.'
        begin_change
        if [ "$mode" = sub-manual ] && ! is_json;then save_subscription;fi
        if [ -s "$manual" ];then cp "$manual" "$work/links"; else cp "$ROOT/links.txt" "$work/links"; fi
        echo '[]' > "$work/rules"
        prepare_source
        rm -f "$manual" "$meta" "$ROOT/profile.json"
        if [ "$mode" = sub-manual ];then
            if [ -s "$work/saved" ];then mv "$work/saved" "$saved";fi
            complete_change 'Используется ручной список VLESS.'
        else
            rm -f "$saved"
            complete_change 'Подписка удалена. Используется ручной список VLESS.'
        fi
        exit 0 ;;
    *) exit 2 ;;
esac
if [ "$mode" = sub-json ]; then
    jq -ce '.profile|select(type=="object" and (.outbounds|type=="array"))' "$input" > "$work/body" || stop 'Нужен JSON Xray с outbounds.'
    jq -Rsec -f "$SYSTEM/subscription.jq" "$work/body" > "$work/options" 2>/dev/null || stop 'Не удалось прочитать JSON Xray.'
    jq -ce --slurpfile req "$input" 'select(length==1)|.[0]|.name=$req[0].name|select(.name|type=="string" and length>0 and length<=96 and (explode|all(.[];.>=32 and .!=127)))' "$work/options" > "$work/selected" || stop 'Проверь имя и структуру профиля.'
else
if [ "$mode" = sub-list ]; then rm -f "$list" "$preview"; fi
# No URL in process arguments, log output or preview responses.
jq -er '.url | select(type=="string" and startswith("https://") and length<=4096 and
    (explode|all(.[];.>=33 and .<=126 and .!=34 and .!=92 and .!=35)) and
    (split("/")[2]|length>0 and (contains("@")|not))) | "url = "+tojson' "$input" > "$work/curl" 2>/dev/null || stop 'Нужна прямая HTTPS-ссылка на подписку.'
if [ "$mode" = sub-import ] || { [ "$mode" = sub-list ] && jq -e '.extract==true' "$input" >/dev/null; }; then
    jq -e '.url|length>0' "$input" >/dev/null || stop 'Введи ссылку для импорта.'
    if [ ! -s "$ROOT/import-seed" ]; then
        cat /proc/sys/kernel/random/uuid > "$work/seed" || stop 'Ошибка создания идентификатора.'
        mv "$work/seed" "$ROOT/import-seed"
    fi
    import_id=$( { cat "$ROOT/import-seed";jq -r '.url|split("/")[2]|ascii_downcase' "$input"; } | sha256sum | cut -c1-32)
    release=$(head -n1 /etc/openwrt_version 2>/dev/null | tr -cd 'A-Za-z0-9._-' | cut -c1-64)
    jq -c --arg id "$import_id" --arg version "${release:-unknown}" '
        .device={id:$id,model:"Router",os:"OpenWrt",version:$version}' "$input" > "$work/import-request"
    input=$work/import-request
fi
redirects=3
if jq -e '.device!=null' "$input" >/dev/null; then
    redirects=0
    jq -ce '
        def identifier: type=="string" and length>=10 and length<=64 and
            (explode|all(.[];(.>=48 and .<=57) or (.>=65 and .<=90) or (.>=97 and .<=122) or .==45 or .==61));
        def field: type=="string" and length<=80 and
            (explode|all(.[];.>=32 and .<=126 and .!=34 and .!=92));
        .device | select(type=="object" and (.id=="" or (.id|identifier))) |
        {id,model:(.model // ""),os:(.os // ""),version:(.version // "")} |
        select((.model|field) and (.os|field) and (.version|field))
    ' "$input" > "$work/device" 2>/dev/null || stop 'Проверь HWID и параметры устройства.'
    jq -r '
        {"x-hwid":.id,"x-device-model":.model,"x-device-os":.os,"x-ver-os":.version}
        | to_entries[] | select(.value!="") | "header = "+((.key+": "+.value)|tojson)
    ' "$work/device" >> "$work/curl"
else
    stop 'Открой «Параметры подписки» и заново примени профиль с параметрами устройства.'
fi

trace=/tmp/xray-smart-sub-trace
host_id=$(jq -er '.url|split("/")[2]|ascii_downcase' "$input" | sha256sum | cut -d ' ' -f1)
printf '%s\n' 'header = "X-Device-Locale: ru"' >> "$work/curl"
# Resolve placeholders only in the private curl config. Keep the template in metadata.
jq -er --slurpfile device "$work/device" '
    $device[0] as $d |
    def valid: type=="string" and length<=256 and (explode|all(.[];.>=32 and .<=126))
        and (startswith(" ")|not) and (endswith(" ")|not);
    (.userAgent // "") | select(valid) |
    select(((contains("{os}") or contains("{os_lower}"))|not) or $d.os!="") |
    select((contains("{hwid}")|not) or $d.id!="") |
    split("{hwid}") | join($d.id) |
    split("{os_lower}") | join($d.os|ascii_downcase) |
    split("{os}") | join($d.os) |
    select(valid) | "user-agent = "+tojson
' "$input" >> "$work/curl" 2>/dev/null || stop 'Проверь поля шаблона User-Agent и длину строки после подстановки (до 256 символов ASCII).'
request_id=$(sha256sum "$work/curl" | cut -d ' ' -f1)
best_rank=0
failure='Сервер подписки недоступен.'
record_failure(){
    printf '%s · %s\n' "$path_name" "$2" >> "$trace"
    if [ "$1" -gt "$best_rank" ]; then
        best_rank=$1
        failure="$path_name · $2"
    fi
}
fetch_subscription(){
    : > "$trace"
    now=$(date +%s)
    if [ -s "$cooldown" ]; then
        read -r blocked_until blocked_host < "$cooldown" || true
        if [ "$blocked_host" = "$host_id" ] && [ "$blocked_until" -gt "$now" ]; then
            stop "HTTP 429 · повтори через $((blocked_until-now)) с."
        fi
    fi
    set -- --globoff --connect-timeout 10 --max-time 35 --max-filesize 524288 --max-redirs "$redirects" \
        --header 'Accept: application/json, text/plain, */*' --dump-header "$work/headers"
    for via in $(smart_ports); do
        if [ "$via" = 0 ]; then
            path_name='Напрямую'
        else
            path_name="VLESS №$((via-10840))"
        fi
        rm -f "$work/body" "$work/headers"
        rc=0
        timing='%{http_code} %{time_namelookup} %{time_connect} %{time_appconnect} %{time_starttransfer}'
        stats=$(XRAY_SUB_DUAL_STACK=1 smart_get "$via" "$@" --config "$work/curl" --write-out "$timing" -o "$work/body" 2>/dev/null) || rc=$?
        http=${stats%% *}
        case "$http" in
            3[0-9][0-9])
                if [ "$redirects" = 0 ]; then
                    stop 'Для регистрации устройства нужна конечная HTTPS-ссылка без перенаправления.'
                fi ;;
            429)
                retry=$(awk 'tolower($1)=="retry-after:" {gsub(/\r/,"",$2); if($2~/^[0-9]+$/ && length($2)<=8) wait_s=$2} END {print wait_s+0}' "$work/headers" 2>/dev/null || echo 0)
                [ "$retry" -gt 0 ] || retry=60
                echo "$(( $(date +%s) + retry )) $host_id" > "$cooldown"
                record_failure 6 "HTTP 429 · повтори через $retry с."
                stop "$failure" ;;
            [45][0-9][0-9])
                record_failure 3 "Сервер подписки вернул HTTP $http."
                continue ;;
        esac
        if [ "$rc" != 0 ]; then
            case "$rc" in
                63) stop 'Размер подписки превышает 512 КиБ.' ;;
                60) record_failure 2 'Ошибка проверки сертификата HTTPS.' ;;
                6) record_failure 2 'Ошибка DNS сервера подписки.' ;;
                28)
                    phase=$(printf '%s\n' "$stats" | awk '{
                        if ($5+0>0) print "загрузка ответа"
                        else if ($4+0>0) print "ожидание ответа HTTP"
                        else if ($3+0>0) print "подключение через прокси или TLS"
                        else if ($2+0>0) print "подключение TCP"
                        else print "DNS или начало соединения"
                    }')
                    record_failure 1 "Тайм-аут · $phase."
                    ;;
                *) record_failure 1 "Ошибка соединения curl $rc." ;;
            esac
            continue
        fi
        if [ ! -s "$work/body" ]; then record_failure 3 'Сервер вернул пустой ответ.'; continue; fi
        [ "$(wc -c < "$work/body")" -le 524288 ] || stop 'Размер подписки превышает 512 КиБ.'
        if jq -Rsec -f "$SYSTEM/subscription.jq" "$work/body" > "$work/options" 2>/dev/null; then
            printf '%s · профили получены\n' "$path_name" >> "$trace"
            return 0
        fi
        if jq -e 'type=="object" or type=="array"' "$work/body" >/dev/null 2>&1; then
            record_failure 5 'Получен JSON. Нужен профиль с 1–64 узлами VLESS с Reality или TLS.'
        elif head -c 512 "$work/body" | grep -qiE '<html|<!doctype html'; then
            record_failure 4 'Получена HTML-страница. Проверь прямую ссылку подписки.'
        else
            record_failure 4 'Ответ получен. Не удалось распознать VLESS, Base64 или Xray JSON.'
        fi
    done
    stop "$failure"
}
use_preview(){
    [ -s "$preview" ] || return 1
    jq -ce --arg request "$request_id" --argjson now "$(date +%s)" '
        select(.request==$request and .expires>$now) | .options
    ' "$preview" > "$work/options" 2>/dev/null
}
case "$mode" in
    sub-apply|sub-import) use_preview || fetch_subscription ;;
    *) fetch_subscription ;;
esac
if [ "$mode" = sub-list ]; then
    expires=$(( $(date +%s) + 180 ))
    public_options
    jq -c --arg request "$request_id" --argjson expires "$expires" '
        {request:$request,expires:$expires,options:.}
    ' "$work/options" > "$work/preview"
    mv "$work/preview" "$preview"
    mv "$work/public" "$list"
    note 'Выбери подключение из списка.'
    exit 0
fi
jq -ec --slurpfile pick "$input" '[.[]|select(.name==$pick[0].name)]|select(length==1)|.[0]' "$work/options" > "$work/selected" || stop 'Имя отсутствует или повторяется. Обнови список подключений.'
fi
if jq -e '.issue!=null' "$work/selected" >/dev/null; then
    stop "$(jq -r '.issue' "$work/selected")"
fi
if jq -e '(.skipped // 0)>0' "$work/selected" >/dev/null; then
    case "$mode" in
        daily|sub-refresh)
            jq -e --slurpfile previous "$input" '.skipped==$previous[0].skipped' "$work/selected" >/dev/null ||
                stop 'Изменилось число несовместимых узлов. Проверь профиль вручную.' ;;
    esac
fi
if [ "$mode" = sub-import ];then
    echo '[]' > "$work/rules"
else
    if jq -e '.complex and (.reason|type=="string")' "$work/selected" >/dev/null;then
        stop "$(jq -r '.reason' "$work/selected"). Прежний профиль сохранён."
    fi
    # Match the saved label exactly on refresh; never silently change exits.
    jq -ce --slurpfile request "$input" '
        ($request[0].lanEntry // "") as $pick |
        (.entries // []) as $choices |
        ([.rules[].inboundTag[]?]|unique) as $all |
        select(if $pick!="" then ($all|index($pick))!=null else ($choices|length)==0 end) |
        .rules |= [ .[] | select(.inboundTag==null or $pick=="" or (.inboundTag|index($pick))!=null) | del(.inboundTag) ] |
        .lanEntry=$pick
    ' "$work/selected" > "$work/mapped" || stop 'Выбери вход профиля для LAN в разделе «Подключения». Прежние настройки сохранены.'
    mv "$work/mapped" "$work/selected"
    jq -ce 'select(.complex==false and .group!=true) |
        [{defaultSlot:(.defaultSlot // 1),strategy:(.strategy // "AsIs"),groups:(.groups // [])} + (if .resolver then {resolver} else {} end)] + .rules' "$work/selected" > "$work/rules" ||
        stop 'Правила этого профиля не поддерживаются. Для импорта узлов открой «Ручные ключи».'
fi
if [ "$mode" = sub-json ]; then
    jq -c --slurpfile item "$work/selected" '.[0]+={manualJSON:true,name:$item[0].name}' "$work/rules" > "$work/json-rules"
    mv "$work/json-rules" "$work/rules"
fi
[ "$(wc -c < "$work/rules")" -le 49152 ] || stop 'Правила профиля больше 48 КБ.'
jq -r '.links[]' "$work/selected" > "$work/links"
if { [ "$mode" = sub-json ] && [ -s "$ROOT/links.txt" ] && jq -e '.saveOnly==true' "$input" >/dev/null; } ||
   { [ "$mode" = sub-import ] && has_profile; };then
    sh "$SYSTEM/installer.sh" validate-links "$work/links" > "$work/check" 2>&1 || stop 'Поддерживаются только ключи VLESS с Reality или TLS.'
fi
if [ "$mode" = sub-json ];then
    old=/dev/null
    if [ -s "$catalog" ]; then old=$catalog;fi
    jq -cne --slurpfile old "$old" --slurpfile item "$work/selected" --slurpfile p "$work/rules" '
       ($old[0] // []) | select(all(.[];.name!=$item[0].name)) | . + [{name:$item[0].name,links:$item[0].links,profile:$p[0]}]' > "$work/library" || stop 'Такое имя уже занято.'
    [ "$(wc -c < "$work/library")" -le 98304 ] || stop 'Не хватает места в списке JSON (96 КиБ).'
    if jq -e '.saveOnly==true' "$input" >/dev/null && [ -s "$ROOT/links.txt" ]; then
        smart_storage_ready || stop 'Не хватает места.'
        mv "$work/library" "$catalog" || stop 'Не удалось сохранить ключ.'
        note 'Ключ добавлен. Активное подключение не менялось.'
        exit 0
    fi
    json_activate
fi
if [ "$mode" = sub-import ]; then
    if has_profile; then
        smart_storage_ready || stop 'Не хватает места.'
        chmod 600 "$work/links" && mv "$work/links" "$manual" || stop 'Не удалось сохранить ручные ключи.'
        rm -f "$list" "$preview"
        note 'Ключи импортированы. Активное подключение не менялось.'
        exit 0
    fi
    smart_storage_ready || stop 'Не хватает места.'
    begin_change
    prepare_source
    complete_change 'Ключи выбранного подключения импортированы в ручной список.'
    exit 0
fi
device_file=/dev/null
[ ! -s "$work/device" ] || device_file=$work/device
public_options
jq -c --slurpfile choices "$work/public" --slurpfile selected "$work/selected" --slurpfile device "$device_file" '
    {url,name,choices:$choices[0],userAgent:(.userAgent // ""),hwid:(($device[0].id // "")!="")}
    + (if ($selected[0].lanEntry // "")!="" then {lanEntry:$selected[0].lanEntry} else {} end)
    + (if ($device|length)>0 then {device:$device[0]} else {} end)
    + (if ($selected[0].skipped // 0)>0 then {skipped:$selected[0].skipped} else {} end)
' "$input" > "$work/meta"
if cmp -s "$work/links" "$ROOT/links.txt" && cmp -s "$work/rules" "$ROOT/profile.json" && cmp -s "$work/meta" "$meta";then
    [ "$mode" != sub-apply ] || rm -f "$preview" "$list"
    if [ "$mode" = sub-apply ] && [ ! -f "$ROOT/enabled" ];then complete_change 'Подписка выбрана.';else note 'Подписка проверена. Изменений нет.';fi
    exit 0
fi
activate_subscription
complete_change 'Подписка применена. Работают маршруты профиля и исключения LAN.'
