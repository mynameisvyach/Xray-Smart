#!/bin/sh
ROOT=/etc/xray-smart
. /usr/libexec/xray-smart/runtime.sh
smart_rotate_logs
work=$(mktemp -d /tmp/xray-smart-status.XXXXXX) || exit 1
trap 'rm -rf "$work"' EXIT
running=false; enabled=false; intercept=false; degraded=false; busy=false
uptime=null;pid=0;stats_ok=false
if ubus call service list '{"name":"xray-smart"}' > "$work/service" 2>/dev/null &&
    jq -e '.["xray-smart"].instances.main.running==true' "$work/service" >/dev/null 2>&1;then
    running=true
    pid=$(jq -r '.["xray-smart"].instances.main.pid // 0' "$work/service")
    case "$pid" in ''|*[!0-9]*) pid=0;; esac
    if [ "$pid" -gt 0 ] && [ -r "/proc/$pid/stat" ];then
        uptime=$(awk 'NR==1 {u=$1;next} $22>0 {print int(u-$22/100)}' /proc/uptime "/proc/$pid/stat" 2>/dev/null)
    fi
fi
[ ! -f "$ROOT/enabled" ] || enabled=true
[ ! -f "$ROOT/degraded" ] || degraded=true
lan=direct
if nft list chain ip xray_smart lan >/dev/null 2>&1; then
    if [ "$running" != true ] || [ "$enabled" != true ]; then
        lan=held
    elif nft list chain ip6 xray_smart lan >/dev/null 2>&1 && smart_policy_ready; then
        lan=intercept
        intercept=true
    else
        lan=partial
    fi
elif nft list table ip xray_smart >/dev/null 2>&1 || nft list table ip6 xray_smart >/dev/null 2>&1; then
    lan=partial
fi
for lock in /tmp/xray-smart-web-job.lock /tmp/xray-smart-update.lock /tmp/xray-smart-restore.lock /tmp/xray-smart-core.lock /tmp/xray-smart-manager-update.lock; do
    [ ! -d "$lock" ] || busy=true
done
printf '{"stat":[]}\n' > "$work/stats.json"
if [ "${1:-}" != brief ] && [ "$running" = true ]; then
    if /usr/bin/xray api statsquery --server=127.0.0.1:10085 --timeout=2 -pattern 'outbound>>>proxy-ru' > "$work/api.json" 2>/dev/null &&
       jq -e 'type=="object"' "$work/api.json" >/dev/null 2>&1; then mv "$work/api.json" "$work/stats.json" && stats_ok=true; fi
fi
: > "$work/probes.txt"
count=$(awk 'NF {n++} END {print n+0}' "$ROOT/links.txt")
i=1
: > "$work/pauses"
if [ "${1:-}" != brief ] && [ -s /tmp/xray-smart-pauses ];then
    smart_now=$(date +%s)
    if ! awk -v n="$smart_now" '$2>n{ok=1;exit}END{exit !ok}' /tmp/xray-smart-pauses;then smart_now=0;fi
else smart_now=0;fi
while [ "${1:-}" != brief ] && [ "$i" -le "$count" ]; do
    if [ -f "/tmp/xray-smart-node-probe-$i" ]; then IFS= read -r delay < "/tmp/xray-smart-node-probe-$i" || delay='…'; echo "$delay" >> "$work/probes.txt"; else echo 'ожидаю проверку' >> "$work/probes.txt"; fi
    [ "$smart_now" = 0 ] || smart_remaining "$i" >> "$work/pauses"
    i=$((i+1))
done
active=$(cat /tmp/xray-smart-active-node 2>/dev/null || echo 0)
case "$active" in ''|*[!0-9]*) active=0 ;; esac
github=$(jq -ce 'select(type=="object" and .available==false)' /tmp/xray-smart-github.json 2>/dev/null || echo '{}')
if [ -s "$ROOT/github-offer.json" ]; then
    github=$(jq -ce --argjson current "$(cat "$ROOT/release-sequence")" 'select(.available==true and .sequence>$current)' "$ROOT/github-offer.json" 2>/dev/null || echo '{}')
    if [ -s /tmp/xray-smart-github.json ] && [ "$(jq -r '.digest' /tmp/xray-smart-github.json)" = "$(echo "$github"|jq -r '.digest')" ] && [ "$github" != '{}' ];then
        github=$(cat /tmp/xray-smart-github.json)
    fi
fi
submode=false;jsonmode=false
case "$(smart_source)" in
    subscription) submode=true ;;
    json) jsonmode=true ;;
esac
jq -n --argjson uptime "${uptime:-null}" --argjson pid "$pid" --argjson stats_ok "$stats_ok" --argjson manualJSON "$jsonmode" --argjson subscription "$submode" --argjson github "$github" --slurpfile pauses "$work/pauses" --argjson active "$active" --slurpfile stats "$work/stats.json" --rawfile probes "$work/probes.txt" \
    --argjson count "$count" --argjson running "$running" --argjson enabled "$enabled" \
    --arg lan "$lan" --argjson intercept "$intercept" --argjson degraded "$degraded" --argjson busy "$busy" \
    --arg pending "$(test ! -f "$ROOT/pending-routes.json" || echo yes)" \
    --arg core_message "$(cat "$ROOT/core-update-message" 2>/dev/null || true)" \
    --argjson core_offer "$(jq -r '.update_available==true' "$ROOT/core-status.json" 2>/dev/null || echo false)" \
    --argjson core_checked "$(if [ -s "$ROOT/core-status.json" ];then echo true;else echo false;fi)" \
    --arg dat_phase "$(cat /tmp/xray-smart-dat-phase 2>/dev/null || true)" \
    --arg dat_check "$(cat /tmp/xray-smart-dat-check 2>/dev/null || true)" \
    --arg manager "$(cat "$ROOT/version" 2>/dev/null || true)" \
    --arg core "$(if [ ! -s /tmp/xray-smart-core-version ] || [ /usr/bin/xray -nt /tmp/xray-smart-core-version ];then /usr/bin/xray version 2>/dev/null | head -n 1 > "$work/version";mv "$work/version" /tmp/xray-smart-core-version;fi;cat /tmp/xray-smart-core-version)" \
    --arg last "$(cat "$ROOT/last-geo-update" 2>/dev/null || echo 'ещё не обновлялись')" \
    --arg job "$(head -c 1024 /tmp/xray-smart-job-status 2>/dev/null || true)" \
    --arg restore "$(cat "$ROOT/restore-status" 2>/dev/null || true)" '
    (reduce ($stats[0].stat // [])[] as $s ({};.[$s.name]=(($s.value|tonumber?) // 0))) as $bytes |
    ($probes|split("\n")) as $delays |
    def bytes($i;$direction): $bytes["outbound>>>proxy-ru"+(("0"+($i|tostring))[-2:])+">>>traffic>>>"+$direction] // 0;
    {pid:$pid,uptime:$uptime,stats_ok:$stats_ok,subscription:$subscription,manualJSON:$manualJSON,core_checked:$core_checked,core_offer:$core_offer,dat_phase:$dat_phase,dat_check:$dat_check,github:$github,active_node:$active,running:$running,enabled:$enabled,lan:$lan,intercept:$intercept,degraded:$degraded,busy:$busy,
     core_update_message:$core_message,routes_pending:($subscription==false and $pending=="yes"),manager_version:$manager,core:$core,last_update:$last,job:$job,restore_status:$restore,
     nodes:[range(1;$count+1) as $i | {index:$i,pause:($pauses[$i-1] // 0),delay:$delays[$i-1],upload:bytes($i;"uplink"),download:bytes($i;"downlink")}]} '
