#!/bin/sh
set -u
umask 077
ROOT=/etc/xray-smart
SYSTEM=/usr/libexec/xray-smart
. "$SYSTEM/runtime.sh"
work=$(mktemp -d /tmp/xray-smart-diag.XXXXXX) || exit 1
trap 'rm -rf "$work"' EXIT
trap 'exit 1' INT TERM HUP
# Export a stable snapshot. Acknowledge only the bytes the browser saved.
report=/tmp/xray-smart-diagnostic.txt
receipt=/tmp/xray-smart-diagnostic.meta
logfile(){
    case "$1" in
        manager) echo "$ROOT/manager.log" ;;
        errors) echo /tmp/xray-smart-error.log ;;
        *) return 1 ;;
    esac
}
snapshot(){
    kind=$1
    file=$(logfile "$kind") || return 1
    printf '\n===== %s =====\n' "$2" >> "$work/final" || return 1
    [ -s "$file" ] || return 0
    size=$(wc -c < "$file") || return 1
    head -c "$size" "$file" > "$work/log" || return 1
    [ "$(wc -c < "$work/log")" = "$size" ] || return 1
    digest=$(sha256sum "$work/log") || return 1
    epoch=$(cat /tmp/xray-smart-log-epoch-"$kind" 2>/dev/null || echo 0)
    printf '%s %s %s %s\n' "$kind" "$size" "${digest%% *}" "$epoch" >> "$work/meta" || return 1
    cat "$work/log" >> "$work/final" || return 1
    rm -f "$work/log"
}
acknowledge(){
    [ -s "$receipt" ] && [ -f "$report" ] || return 1
    exec 3< "$receipt" || return 1
    read -r token <&3 || return 1
    [ -n "$token" ] && [ "$token" = "$1" ] || return 1
    ok=yes
    while read -r kind size digest epoch <&3;do
        file=$(logfile "$kind") || return 1
        [ -s "$file" ] || continue
        [ "$(cat /tmp/xray-smart-log-epoch-"$kind" 2>/dev/null || echo 0)" = "$epoch" ] || { ok=no;continue; }
        head -c "$size" "$file" > "$work/prefix" || return 1
        check=$(sha256sum "$work/prefix") || return 1
        [ "${check%% *}" = "$digest" ] || { ok=no;continue; }
        # Preserve the inode: Xray appends through a long-lived descriptor.
        tail -c "+$((size+1))" "$file" > "$work/new" || return 1
        [ "$(wc -c < "$file")" -eq $((size+$(wc -c < "$work/new"))) ] || { ok=no;continue; }
        if [ -s "$work/new" ];then cat "$work/new" > "$file" || return 1;else : > "$file" || return 1;fi
    done
    rm -f "$report" "$receipt"
    [ "$ok" = yes ]
}
if [ "${1:-}" = acknowledge ];then
    acknowledge "${2:-}" || exit 1
    echo cleared
    exit 0
fi
# Capture the logs before running HTTPS probes, which may themselves emit errors.
cat /proc/sys/kernel/random/uuid > "$work/meta" || exit 1
snapshot errors 'Ошибки Xray' || exit 1
snapshot manager 'Управление' || exit 1
mv "$work/final" "$work/logs" || exit 1
# Read-only checks. Never change selection, restart Xray or download DAT.
routing_details(){
    jq -c '
      .routing as $r |
      {strategy:$r.domainStrategy,defaultExit:.outbounds[0].tag,
       observer:(.observatory.subjectSelector//[]),interval:.observatory.probeInterval},
      ($r.balancers[]?|{group:.tag,strategy:.strategy.type,selectors:.selector,fallback:.fallbackTag}),
      (($r.rules//[])|to_entries[]|.key as $n|.value|
        {order:($n+1),to:(.balancerTag//.outboundTag),
         conditions:(del(.type,.ruleTag,.balancerTag,.outboundTag)|keys)}
        + (if .inboundTag then {input:.inboundTag} else {} end)
        + (if .network then {network} else {} end)
        + (if .domain then {domains:(.domain|length)} else {} end)
        + (if .ip then {ips:(.ip|length)} else {} end))
    ' "$ROOT/config.json" || warn 'Не удалось прочитать порядок правил.'
    [ "$running" = yes ] || return 0
    jq -r '.routing.balancers[]?.tag' "$ROOT/config.json" > "$work/groups"
    while read -r group;do
        case "$group" in auto-proxy|profile-[0-9]|profile-[0-9][0-9]) ;; *) continue;;esac
        if /usr/bin/xray api bi --server=127.0.0.1:10085 --timeout=2 "$group" > "$work/bi" 2>&1 && grep -q 'Selects:' "$work/bi";then
            selected=$(awk '/Selects:/{show=1;next} show&&$2~/^(proxy-ru[0-9]+|profile-loop-[0-9]+|direct|block)$/{print $2}' "$work/bi" | tr '\n' ' ')
            echo "API $group · выбор при проверке ${selected:-пусто}"
        else echo "API $group · нет данных о выборе";fi
    done < "$work/groups"
}
dat_details(){
    mixed=''
    [ "$source_mode" = keys ] || mixed=mixed
    ucode "$SYSTEM/routes.uc" categories "$routes" "$work/categories" "$mixed" || return 1
    smart_profile_categories "${1:-/dev/null}" > "$work/profile" || return 1
    echo '[]' > "$work/empty"
    for kind in geosite geoip;do
        file=$ROOT/geo/$kind.dat
        if [ -s "$file" ];then
            ucode "$SYSTEM/geo-compact.uc" "$file" /dev/null "$work/empty" "$work/catalog" >/dev/null ||
                { warn "Не удалось прочитать категории $kind.";continue; }
        else echo '[]' > "$work/catalog";fi
        jq -c --arg k "$kind" --slurpfile p "$work/profile" --slurpfile have "$work/catalog" '
          def codes:map(ascii_upcase)|unique;
          (.[$k]|codes) as $router | ($p[0][$k]|codes) as $profile |
          {dat:$k,installed:($have[0]|length),missingLocal:($router-$have[0]),missingProfile:($profile-$have[0])}
        ' "$work/categories" || return 1
    done
}
exclusion_details(){
    ucode "$SYSTEM/devices.uc" list > "$work/devices" || return 1
    endpoints=/tmp/xray-smart-endpoints/addresses.json
    [ -s "$endpoints" ] || endpoints=/dev/null
    jq -r --slurpfile ep "$endpoints" '
      .clients as $clients | .now as $now | .exclusions | to_entries[] |
      (.key+1|tostring) as $n | .value | .id as $id |
      if .until>0 and .until<=$now then [$n,"expired","-"]
      elif ($id|startswith("vpn:")) then
         ($id|split(":")) as $v | [$n,"VPN",([$ep[0][]?|select(.host==$v[2] and (.port|tostring)==$v[3] and .proto==$v[1])|.ip+"-"+.proto+"-"+(.port|tostring)]|unique|join(","))]
      elif ($id|contains(":")) then [$n,"MAC",([$id,($clients[]?|select(.mac==$id)|.ip)]|join(","))]
      else [$n,"IPv4",($id|rtrimstr("/32"))] end | @tsv
    ' "$work/devices" > "$work/mapping" || return 1
    awk 'FILENAME==ARGV[1]{kind[$1]=$2; count[$1]=split($3,ids,",");for(i=1;i<=count[$1];i++)key[$1,i]=ids[i];n=$1;next}
      $2=="saddr"||($2=="daddr"&&$5=="dport"){
        id=$3; if($2=="daddr")id=id "-" $4 "-" $6
        for(i=1;i<NF;i++)if($i=="packets"){seen[id]++;hits[id]+=$(i+1)}
      }
      END{for(j=1;j<=n;j++){
        matched=0;total=0
        for(i=1;i<=count[j];i++){k=key[j,i];matched+=seen[k];total+=hits[k]}
        print "Исключение №" j,kind[j],"правил",matched,"пакетов",total
      }}' "$work/mapping" "$work/ip" "$work/ip6"
}
probe_https(){
    probe_result=$(curl -q -4 -sS --proto '=https' --noproxy '' --socks5-hostname "127.0.0.1:$1" --connect-timeout 3 --max-time "$3" -o /dev/null -w '%{http_code} %{time_total}' "$2" 2>/dev/null)
    probe_rc=$?
    case "$probe_rc" in
      0) probe_reason=HTTP;;6) probe_reason=DNS;;7) probe_reason=connect;;28) probe_reason=timeout;;
      35) probe_reason=TLS;;60) probe_reason=certificate;;52) probe_reason=empty;;56) probe_reason=receive;;
      97) probe_reason=SOCKS;;*) probe_reason=curl;;
    esac
    case "$2" in *cloudflare*) target=Cloudflare;; *) target=Google;;esac
    echo "$target curl=$probe_rc ($probe_reason) HTTP/сек ${probe_result:-нет}"
    [ "$probe_rc" = 0 ] && [ "${probe_result%% *}" = 204 ]
}
issues=0
warn(){ issues=$((issues+1)); echo "• $*" >> "$work/problems"; }
: > "$work/problems"
{
echo "Xray Smart · $(date -Iseconds) · https://github.com/mynameisvyach/Xray-Smart"
echo "Сборка $(grep -E '^([0-9]+-v[0-9]+|v[0-9]+[.][0-9]+[.][0-9]+)$' "$ROOT/version") · Xray $(/usr/bin/xray version 2>/dev/null | awk 'NR==1 && $2~/^[0-9.]+$/{print $2}') · $(uname -m)"
echo "OpenWrt $(ubus call system board 2>/dev/null | jq -r '.release.version|select(type=="string" and length>0 and (explode|all(.[];(.>=48 and .<=57) or .==46)))')"
echo 'Схема LAN → исключения MAC/IP и серверы VLESS → TPROXY IPv4 → правила активного источника. Для ручных VLESS при отказе всех узлов возможен прямой доступ.'
echo 'Цель анализа: отделить ошибки DNS, узлов, API, перехвата и DAT. Укажи доказательства и недостающие данные. Проверки выполнены с роутера.'
enabled=no; running=no; fw=no
[ ! -f "$ROOT/enabled" ] || enabled=yes
smart_running && running=yes
nft list table ip xray_smart 2>/dev/null | grep -q tproxy && fw=yes
active=$(cat /tmp/xray-smart-active-node 2>/dev/null || true)
case "$active" in [1-9]|[1-5][0-9]|6[0-4]) ;; *) active=0;;esac
source_mode=$(smart_source)
[ "$source_mode" = keys ] || active='выбор профиля'
empty_tags=$(grep -c 'balancing strategy returns empty tag' "$work/logs" || true)
echo "Ошибок пустого выбора балансировщика в журнале · $empty_tags"
[ "$empty_tags" = 0 ] || warn 'В журнале есть пустой выбор балансировщика. Сверь время, резервный выход и пробы узлов.'
if [ -s "$ROOT/config.json" ];then routing_details;fi
echo "Включено=$enabled процесс=$running TPROXY=$fw активный=$active"
diag_workers=$(smart_probes)
echo "Параллельных проверок сейчас: $diag_workers"
if [ -s "$ROOT/config.json" ];then
    jq -r '"DNS Xray: серверов "+((.dns.servers|length)|tostring)+", перехват порта 53="+(any(.outbounds[]?;.tag=="xs-dns-out")|tostring)+", теги профиля="+((.dns.tag // "" | startswith("xs-resolver"))|tostring)' "$ROOT/config.json" 2>/dev/null || true
fi
if [ "$enabled" = yes ]; then
 [ "$running" = yes ] || warn 'Служба включена, процесс не работает.'
 [ "$fw" = yes ] || warn 'Нет перехвата IPv4. Возможен прямой выход.'
 /etc/init.d/xray-smart enabled >/dev/null 2>&1 || warn 'Автозапуск выключен.'
fi
if [ "$fw" = yes ]; then
 nft list table ip6 xray_smart 2>/dev/null | grep -q drop || warn 'Нет защиты IPv6.'
 ip rule show | grep -Eq 'fwmark 0x67.*lookup 167' || warn 'Нет правила маркировки 0x67.'
 ip route show table 167 | grep -q 'local.*dev lo' || warn 'Нет локального маршрута 167.'
fi
if [ -f /tmp/xray-smart-watchdog-last ];then
 echo "Автовосстановление Xray: $(cat /tmp/xray-smart-watchdog-last)"
fi
for flag in flow_offloading flow_offloading_hw;do
 [ "$(uci -q get "firewall.@defaults[0].$flag")" != 1 ] || warn "$flag включён. Проверь ускорение потоков."
done
for name in cron dnsmasq; do /etc/init.d/$name running >/dev/null 2>&1 || warn "$name не запущен.";done
grep -q '^0,15,30,45 .*midnight[.]sh' /etc/crontabs/root || warn 'Нет ночного задания.'
smart_timeout 6 nslookup example.org 127.0.0.1 >/dev/null 2>&1 && echo 'DNS отвечает' || warn 'Не прошёл запрос локального DNS.'
awk '/MemTotal:|MemAvailable:|SwapFree:/ {print}' /proc/meminfo
for path in /tmp "$ROOT";do df -Pk "$path" | awk -v p="$path" 'END{print p,"свободно КиБ",$4+0}';done
logread 2>/dev/null | grep -Eic 'killed process .*xray|oom-kill.*xray|out of memory.*xray' > "$work/oom"
[ "$(cat "$work/oom")" = 0 ] || warn 'Системный журнал содержит OOM Xray. Это историческое событие.'
for item in routes.json exclusions.json health-settings.json dns.json config.json subscription.json profile.json;do
 [ -f "$ROOT/$item" ] || continue
 jq -e 'type=="object" or type=="array"' "$ROOT/$item" >/dev/null 2>&1 || warn "Ошибка JSON в $item"
done
for kind in geosite geoip;do
 if [ -f "$ROOT/geo/$kind.dat" ];then echo "$kind байт $(wc -c < "$ROOT/geo/$kind.dat")";else echo "$kind отсутствует";fi
done
routes=$ROOT/routes.json
if [ -f "$ROOT/pending-routes.json" ];then routes=$ROOT/pending-routes.json;warn 'Есть ожидающие DAT маршруты.';fi
jq -c '{fallback:(.fallback|select(.=="proxy" or .=="direct" or .=="block")),counts:([.proxy,.direct,.block]|map([.geosite,.geoip,.domains,.ips]|map(length)))}' "$routes" 2>/dev/null
echo 'counts: Proxy, Direct, Block. Внутри GeoSite, GeoIP, домены, IP.'
profile_file=/dev/null
[ ! -s "$ROOT/profile.json" ] || profile_file=$ROOT/profile.json
dat_details "$profile_file" || warn 'Не удалось сравнить локальные категории DAT.'
echo "Исключения $(jq length "$ROOT/exclusions.json" 2>/dev/null), адресов VPN $(jq length /tmp/xray-smart-endpoints/addresses.json 2>/dev/null)"
for family in ip ip6;do
    nft list chain "$family" xray_smart lan 2>/dev/null | tee "$work/$family" | awk -v family="$family" '
        /(ether|ip) saddr .*counter packets .*return/ {
            rules++; for(i=1;i<NF;i++) if($i=="packets") hits+=$(i+1)
        } END {print family, "правил исключений",rules+0,"пакетов после применения",hits+0}'
done
if [ "$fw" = yes ];then exclusion_details || echo 'Нет детализации исключений';fi
if [ -s /tmp/xray-smart-sub-trace ]; then
    echo 'Последняя загрузка подписки'
    tail -18 /tmp/xray-smart-sub-trace
fi
if [ -s /tmp/xray-smart-dat-comparison ]; then
    jq -r '"Сравнение DAT " + .stamp, (["geosite","geoip"][] as $k | .[$k] |
        "\($k) до → кандидат (байт): \(if .old==null then "?" else ([.old[]]|add // 0) end) → \([.new[]]|add // 0); категорий \(.new|length); пропущено по умолчанию \(.covered|length); 5 крупнейших (байт): \([.new[]]|sort|reverse|.[:5])")' /tmp/xray-smart-dat-comparison || true
fi
if [ -s /tmp/xray-smart-dat-memory ]; then echo "Последняя проверка Xray для DAT: $(cat /tmp/xray-smart-dat-memory)"; fi
count=$(awk 'NF{n++} END{print n+0}' "$ROOT/links.txt")
case "$count" in [1-9]|[1-5][0-9]|6[0-4]) ;; *) warn 'Нет допустимого списка узлов.';count=0;;esac
[ ! -f "$ROOT/core-repair" ] || warn 'Ядро было возвращено после ошибки. Требуется проверка пакета через LuCI.'
case "$source_mode" in
 json) echo "Ручной JSON. Узлов $count.";;
 subscription) echo "Подписка. Узлов $count. Выход выбирают правила профиля.";;
 keys) echo "Ручные VLESS. Узлов $count.";;
 *) warn 'Ошибка профиля.';;
esac
if [ "$running" = yes ];then
    if [ "$source_mode" != keys ];then
        echo 'HTTPS через локальный SOCKS профиля, возможен прямой маршрут'
        ok=no
        for url in https://cp.cloudflare.com/generate_204 https://www.gstatic.com/generate_204;do
            if probe_https 10808 "$url" 7;then ok=yes;break;fi
        done
        [ "$ok" = yes ] || warn 'Нет HTTPS 204 по правилам профиля. Сравни с отдельными узлами.'
    fi
    echo 'Разовые HTTPS-пробы через отдельные выходы. Выбор службы не меняется.'
    index=1
    while [ "$index" -le "$count" ];do
        (
            port=$((10840+index))
            if probe_https "$port" https://cp.cloudflare.com/generate_204 5 ||
               probe_https "$port" https://www.gstatic.com/generate_204 5;then
                touch "$work/pass-$index"
            fi
        ) > "$work/node-$index" &
        if [ $((index%diag_workers)) -eq 0 ];then wait;fi
        index=$((index+1))
    done
    wait
    index=1;good=0
    while [ "$index" -le "$count" ];do
        printf 'Узел №%s ' "$index"
        if [ "$source_mode" = keys ];then printf '(пауза %s с) ' "$(smart_remaining "$index")";fi
        cat "$work/node-$index"
        if [ -f "$work/pass-$index" ];then good=$((good+1));fi
        index=$((index+1))
    done
    echo "HTTPS 204 · $good из $count"
    [ "$good" -gt 0 ] || warn 'Ни один узел не вернул HTTPS 204.'
    if [ "$good" -gt 0 ] && [ "$active" = 0 ];then warn 'Есть ответы HTTPS без активного ключа. Проверь паузы, API и применение nft.';fi
fi
if [ -s "$ROOT/config.json" ];then
    echo 'Конфигурация Xray (сводка без адресов и ключей)'
    jq -c '{inbounds:(.inbounds|length),outbounds:([.outbounds[]? | .protocol | if .=="vless" or .=="dns" or .=="freedom" or .=="blackhole" then . else "other" end]|group_by(.)|map({protocol:.[0],count:length})),
        routing:{rules:(.routing.rules|length),balancers:(.routing.balancers|length),domainRules:([.routing.rules[]?|select(.domain)]|length),ipRules:([.routing.rules[]?|select(.ip)]|length)}}' "$ROOT/config.json" || warn 'Не удалось прочитать конфигурацию Xray.'
fi
} > "$work/body" 2>/dev/null
{ echo "Замечаний: $issues";cat "$work/problems" "$work/body"; } > "$work/final" || exit 1
cat "$work/logs" >> "$work/final" || exit 1
mv "$work/final" "$report" && mv "$work/meta" "$receipt" || exit 1
echo "Диагностика завершена. Замечаний: $issues"

