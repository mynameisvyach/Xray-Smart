#!/bin/sh
ROOT=/etc/xray-smart
. /usr/libexec/xray-smart/runtime.sh
work=$(mktemp -d /tmp/xray-smart-status.XXXXXX) || exit 1
trap 'rm -rf "$work"' EXIT
running=false; enabled=false; intercept=false; degraded=false; busy=false
uptime=null;pid=0
if pid=$(ubus call service list '{"name":"xray-smart"}' 2>/dev/null |
    jq -er '.["xray-smart"].instances.main | select(.running==true) | .pid // 0');then
    running=true
    case "$pid" in ''|*[!0-9]*) pid=0;; esac
    if [ "$pid" -gt 0 ] && [ -r "/proc/$pid/stat" ];then
        uptime=$(awk 'NR==1 {u=$1;next} $22>0 {print int(u-$22/100)}' /proc/uptime "/proc/$pid/stat" 2>/dev/null)
    fi
else pid=0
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
github='{}'
if [ -s /tmp/xray-smart-github.json ] || [ -s "$ROOT/github-offer.json" ];then
    # Prefer the last check, including failures. Only offer a verified matching release.
    offer="$ROOT/github-offer.json"
    [ -s "$offer" ] || offer=/dev/null
    recent=/tmp/xray-smart-github.json
    [ -s "$recent" ] || recent=/dev/null
    github=$(jq -cn --argjson current "$(cat "$ROOT/release-sequence")" --slurpfile saved "$offer" --slurpfile last "$recent" '
        ($last[0] // $saved[0] // {}) |
        if .available==false then .
        elif .available==true and $saved[0].available==true and .sequence>$current and
            .sequence==$saved[0].sequence and .digest==$saved[0].digest then .
        else {} end' 2>/dev/null || echo '{}')
fi
submode=false;jsonmode=false
case "$(smart_source)" in
    subscription) submode=true ;;
    json) jsonmode=true ;;
esac
jq -n --argjson uptime "${uptime:-null}" --argjson pid "$pid" --argjson manualJSON "$jsonmode" --argjson subscription "$submode" --argjson github "$github" --slurpfile pauses "$work/pauses" --argjson active "$active" --rawfile probes "$work/probes.txt" \
    --argjson count "$count" --argjson running "$running" --argjson enabled "$enabled" \
    --arg lan "$lan" --argjson intercept "$intercept" --argjson degraded "$degraded" --argjson busy "$busy" \
    --arg pending "$(test ! -f "$ROOT/pending-routes.json" || echo yes)" \
    --argjson core_repair "$(if [ -f "$ROOT/core-repair" ];then echo true;else echo false;fi)" \
    --arg core_message "$(cat "$ROOT/core-update-message" 2>/dev/null || true)" \
    --argjson core_offer "$(jq -r '.update_available==true' "$ROOT/core-status.json" 2>/dev/null || echo false)" \
    --argjson core_checked "$(if [ -s "$ROOT/core-status.json" ];then echo true;else echo false;fi)" \
    --arg dat_phase "$(cat /tmp/xray-smart-dat-phase 2>/dev/null || true)" \
    --arg dat_check "$(cat /tmp/xray-smart-dat-check 2>/dev/null || true)" \
    --arg manager "$(cat "$ROOT/version" 2>/dev/null || true)" \
    --arg core "$(if [ ! -s /tmp/xray-smart-core-version ] || [ /usr/bin/xray -nt /tmp/xray-smart-core-version ];then /usr/bin/xray version 2>/dev/null | head -n 1 > "$work/version";mv "$work/version" /tmp/xray-smart-core-version;fi;cat /tmp/xray-smart-core-version)" \
    --arg smart_date "$(cat "$ROOT/last-smart-update" 2>/dev/null)" --arg core_date "$(cat "$ROOT/last-core-update" 2>/dev/null)" \
    --arg core_checked_at "$(cat "$ROOT/last-core-check" 2>/dev/null)" --arg geo_checked_at "$(cat "$ROOT/last-geo-check" 2>/dev/null)" \
    --arg last "$(cat "$ROOT/last-geo-update" 2>/dev/null || echo 'ещё не обновлялись')" \
    --arg job "$(head -c 1024 /tmp/xray-smart-job-status 2>/dev/null || true)" \
    --arg restore "$(cat "$ROOT/restore-status" 2>/dev/null || true)" '
    ($probes|split("\n")) as $delays |
    {pid:$pid,uptime:$uptime,subscription:$subscription,manualJSON:$manualJSON,core_checked:$core_checked,core_repair:$core_repair,core_offer:($core_offer or $core_repair),dat_phase:$dat_phase,dat_check:$dat_check,github:$github,active_node:$active,running:$running,enabled:$enabled,lan:$lan,intercept:$intercept,degraded:$degraded,busy:$busy,
     core_update_message:$core_message,smart_date:$smart_date,core_date:$core_date,core_checked_at:$core_checked_at,geo_checked_at:$geo_checked_at,routes_pending:($pending=="yes"),manager_version:$manager,core:$core,last_update:$last,job:$job,restore_status:$restore,
     nodes:[range(1;$count+1) as $i | {index:$i,pause:($pauses[$i-1] // 0),delay:$delays[$i-1]}]} '
