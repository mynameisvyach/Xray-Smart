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
echo "Исключения $(jq length "$ROOT/exclusions.json" 2>/dev/null), адресов VPN $(jq length /tmp/xray-smart-endpoints/addresses.json 2>/dev/null)"
for family in ip ip6;do
    nft list chain "$family" xray_smart lan 2>/dev/null | awk -v family="$family" '
        /(ether|ip) saddr .*counter packets .*return/ {
            rules++; for(i=1;i<NF;i++) if($i=="packets") hits+=$(i+1)
        } END {print family, "правил исключений",rules+0,"пакетов после применения",hits+0}'
done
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
source_mode=$(smart_source)
if [ "$source_mode" != keys ]; then
case "$source_mode" in json) echo "Ручной JSON. Узлов $count. Сначала действуют локальные правила.";; subscription) echo "Подписка. Узлов $count. Выход выбирают правила профиля.";; *) warn 'Ошибка профиля.';; esac
if [ "$running" = yes ];then
    ok=no
    for url in https://cp.cloudflare.com/generate_204 https://www.gstatic.com/generate_204;do
        reply=$(curl -q -fsS --proto '=https' --noproxy '' --socks5-hostname 127.0.0.1:10808 --connect-timeout 3 --max-time 7 -o /dev/null -w '%{http_code} %{time_total}' "$url" 2>/dev/null) || continue
        case "$reply" in "204 "*) echo "HTTPS через правила профиля: $reply с. Возможен прямой маршрут.";ok=yes;break;;esac
    done
    [ "$ok" = yes ] || warn 'Нет HTTPS 204 через локальный SOCKS профиля. Возможен запрет контрольных адресов правилами.'
fi
else
echo "Узлов $count. Проверка HTTPS 204 через SOCKS. Пауза в секундах."
if [ "$running" = yes ];then
index=1
while [ "$index" -le "$count" ]; do
    (
        port=$((10840+index))
        result=''
        for url in https://cp.cloudflare.com/generate_204 https://www.gstatic.com/generate_204; do
            result=$(curl -q -4 -fsS --proto '=https' --noproxy '' --socks5-hostname "127.0.0.1:$port" --connect-timeout 3 --max-time 7 -o /dev/null -w '%{http_code} %{time_total}' "$url" 2>/dev/null) && case "$result" in "204 "*) break;; esac
            result=''
        done
        printf '%s\n' "$result" > "$work/node-$index"
    ) &
    if [ $((index%diag_workers)) -eq 0 ];then wait;fi
    index=$((index+1))
done
wait
index=1; good=0
while [ "$index" -le "$count" ]; do
    result=$(cat "$work/node-$index")
    if [ -n "$result" ]; then echo "Ключ $index (пауза $(smart_remaining "$index")): HTTPS $result с"; good=$((good+1)); else warn "Ключ $index: оба HTTPS-запроса не прошли (это не ICMP ping)."; fi
    index=$((index+1))
done
[ "$good" -gt 0 ] || warn 'Нет узлов, прошедших проверку. Перехват принудительно не включался.'
if [ "$good" -gt 0 ] && [ "$active" = 0 ];then warn 'Есть ответы HTTPS без активного ключа. Проверь паузы, API и применение nft.';fi
fi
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

