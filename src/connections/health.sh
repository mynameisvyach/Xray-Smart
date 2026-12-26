#!/bin/sh
set -eu
ROOT=/etc/xray-smart
umask 077

. /usr/libexec/xray-smart/runtime.sh
if [ "${1:-}" = watchdog ];then
 smart_reap_jobs
 [ -f "$ROOT/enabled" ] || smart_rotate_logs
 if [ ! -d /tmp/xray-smart-restore.lock ] && [ ! -d /tmp/xray-smart-web-job.lock ];then
    if [ -d "$ROOT/.restore-pending" ];then
        smart_import_recover || exit 1
        if [ -f "$ROOT/enabled" ];then
            /etc/init.d/xray-smart enable
            XS_RELOAD=1 /etc/init.d/xray-smart restart
        else
            /etc/init.d/xray-smart stop
            /etc/init.d/xray-smart disable
        fi
    elif [ -d "$ROOT/.restore-prep" ] || [ -d "$ROOT/.restore-done" ];then
        rm -rf "$ROOT/.restore-prep" "$ROOT/.restore-done"
    fi
 fi
 smart_watchdog || true
 stamp=$(date +%s)
 for f in /tmp/xray-smart-copy-in /tmp/xray-smart-copy-out /tmp/xray-smart-sub-preview;do
    [ -f "$f" ] || continue
    modified=$(stat -c %Y "$f" 2>/dev/null || date -r "$f" +%s 2>/dev/null || echo 0)
    case "$modified" in ''|*[!0-9]*) continue;;esac
    if [ "$modified" -gt "$stamp" ] || [ $((stamp-modified)) -ge 180 ];then rm -f "$f";fi
 done
 last=0
 [ ! -f /tmp/xray-smart-watch ] || read -r last < /tmp/xray-smart-watch || last=0
 if [ "$stamp" -ge "$last" ] && [ $((stamp-last)) -lt 45 ];then exit 0;fi
fi
target=${XRAY_SELECT:-0}
manual=${XRAY_MANUAL:-0}
forced=${XRAY_HEALTH_FORCE:-0}
abort_check(){ echo "$1"; exit 1; }
for lock in manager-update restore update core; do
 [ "$lock" != manager-update ] || [ "${XRAY_SMART_UPDATER:-0}" != 1 ] || continue
 [ "$lock" != update ] || [ "${XRAY_GEO_COMMITTED:-0}" != 1 ] || continue
 if [ -d "/tmp/xray-smart-$lock.lock" ];then echo 'Идёт обновление или восстановление.';exit 75;fi
done
[ -f "$ROOT/enabled" ] || abort_check 'Сначала включи Xray.'
tries=0
while ! smart_health_lock; do
 [ "$manual$forced" != 00 ] || exit 0
 if [ "$tries" -ge 15 ];then
  echo 'Проверка занята. Действующие правила сохранены.'
  exit 75
 fi
 tries=$((tries+1)); sleep 1
done
work=''
trap 'rm -rf "$work";smart_health_unlock' EXIT
trap 'exit 1' HUP INT TERM
work=$(mktemp -d /tmp/xray-smart-health.XXXXXX)
# A missing ubus response is not evidence that the tunnel failed.
smart_running || { sleep 1; smart_running || {
 if ubus call service list '{"name":"xray-smart"}' 2>/dev/null | jq -e '.["xray-smart"].instances.main.running == false' >/dev/null 2>&1;then
  smart_detach;abort_check 'Служба остановлена.'
 fi
 abort_check 'Статус Xray недоступен. Действующие правила сохранены.'
}; }
setting(){ jq -r --arg key "$1" --argjson default "$2" '.[$key] // $default' "$ROOT/health-settings.json" 2>/dev/null || echo "$2"; }
now=$(date +%s);next=0
[ ! -s /tmp/xray-smart-health-next ] || read -r next < /tmp/xray-smart-health-next || next=0
refresh_fw(){
 echo "$now" > /tmp/xray-smart-fw-time
 sh /usr/libexec/xray-smart/endpoints.sh || return 1
 hash=$({ ucode /usr/libexec/xray-smart/devices.uc rules 4 2>/dev/null;ucode /usr/libexec/xray-smart/devices.uc rules 6 2>/dev/null;cat /tmp/xray-smart-endpoints/4.nft /tmp/xray-smart-endpoints/6.nft; } | sha256sum | cut -d ' ' -f1)
 saved=$(cat /tmp/xray-smart-exclusions-active 2>/dev/null || true)
 if [ "$hash" != "$saved" ] || ! nft list chain ip xray_smart lan >/dev/null 2>&1 || ! nft list chain ip6 xray_smart lan >/dev/null 2>&1 || ! smart_policy_ready;then XRAY_EXCLUSIONS_ONLY=1 sh "$ROOT/firewall.sh";fi
}
if smart_profile_active; then
 [ "$manual" = 0 ] && [ "$target" = 0 ] || abort_check 'Выбор ключа доступен только в режиме VLESS.'
 last=$(cat /tmp/xray-smart-sub-fw 2>/dev/null || echo 0)
 if [ "$forced" != 1 ] && [ "$now" -ge "$last" ] && [ $((now-last)) -lt 15 ];then exit 0;fi
 rm -f "$ROOT/degraded" /tmp/xray-smart-active-node /tmp/xray-smart-health-success /tmp/xray-smart-health-next
 echo "$now" > /tmp/xray-smart-healthy
 refresh_fw || exit 1
 echo "$now" > /tmp/xray-smart-sub-fw
 exit 0
fi
pid=$(pidof xray 2>/dev/null || true)
oldpid=$(cat /tmp/xray-smart-health-pid 2>/dev/null || true)
if [ "$manual" != 1 ] && [ "${XRAY_HEALTH_FORCE:-0}" != 1 ] && [ "$pid" = "$oldpid" ] && [ "$now" -lt "$next" ];then
 lastfw=0
 [ ! -s /tmp/xray-smart-fw-time ] || read -r lastfw < /tmp/xray-smart-fw-time || lastfw=0
 [ ! -f /tmp/xray-smart-health-success ] || [ $((now-lastfw)) -lt 15 ] || refresh_fw
 exit 0
fi
read -r active_interval reserve_interval cooldown percent minimum stable <<SETTINGS
$(jq -r '[.active_interval//15,.reserve_interval//60,.switch_cooldown//300,.improvement_percent//30,.improvement_ms//100,.stable_rounds//3]|@tsv' "$ROOT/health-settings.json" 2>/dev/null || echo '15 60 300 30 100 3')
SETTINGS
printf '%s\n' "$pid" > /tmp/xray-smart-health-pid
printf '%s\n' "$((now+active_interval))" > /tmp/xray-smart-health-next
count=$(awk 'NF{n++}END{print n+0}' "$ROOT/links.txt")
case "$count" in [1-9]|[1-5][0-9]|6[0-4]) ;; *) smart_detach;exit 1;;esac
current=$(cat /tmp/xray-smart-active-node 2>/dev/null || echo 0)
case "$current" in [1-9]|[1-5][0-9]|6[0-4]) [ "$current" -le "$count" ] || current=0;;*)current=0;;esac
cp "$ROOT/links.txt" "$work/links"
probe(){
 if { [ "$target" != "$1" ] && [ "$(smart_remaining "$1")" -gt 0 ]; } || { [ "$manual" = 1 ] && [ "$(smart_id "$1")" = "$previous_id" ]; }; then
  touch "$work/done-$1";return 0
 fi
 index=$1;result=''
 for url in https://cp.cloudflare.com/generate_204 https://www.gstatic.com/generate_204;do
  result=$(curl -q -4 -fsS --proto '=https' --noproxy '' --socks5-hostname "127.0.0.1:$((10840+index))" --connect-timeout 2 --max-time 3 -o /dev/null -w '%{http_code} %{time_total}' "$url" 2>/dev/null) && case "$result" in "204 "*) result=${result#* }; break;; esac
  result=''
 done
 if [ -n "$result" ];then
  ms=$(awk -v s="$result" 'BEGIN{printf "%.0f",s*1000}')
  printf '%s\n' "$ms" > "$work/value-$index.new";mv "$work/value-$index.new" "$work/value-$index"
  printf '%s ms\n' "$ms" > "/tmp/xray-smart-node-probe-$index"
 else echo 'нет ответа' > "/tmp/xray-smart-node-probe-$index";fi
 touch "$work/done-$index"
}
probe_pool(){
 workers=$(smart_probes)
 # While healthy, scan rotating batches. Always recheck the best challenger.
 first=0;total=$count
 if [ "${current_ok:-no}" = yes ] && [ "$forced" = 0 ] && [ "$count" -gt $((workers*2+1)) ];then
  total=$((workers*2))
  if [ -s /tmp/xray-smart-scan ];then read -r first < /tmp/xray-smart-scan || first=0;fi
  echo "$(((first+total)%count))" > /tmp/xray-smart-scan
  if [ -s /tmp/xray-smart-better-node ];then
   read -r challenger rounds < /tmp/xray-smart-better-node || challenger=0
   if [ "$challenger" -gt 0 ] && [ "$challenger" -le "$count" ] && [ "$challenger" != "$current" ];then probe "$challenger";fi
  fi
 fi
 worker=1
 while [ "$worker" -le "$workers" ] && [ "$worker" -le "$count" ];do
  (
   next=$worker
   while [ "$next" -le "$total" ];do
    [ ! -f "$work/selected" ] || break
    slot=$(((first+next-1)%count+1))
    [ -f "$work/done-$slot" ] || probe "$slot"
    next=$((next+workers))
   done
  ) &
  worker=$((worker+1))
 done
}
apply(){
 chosen=$1;reason=$2
 [ -f "$ROOT/enabled" ] && [ "$(pidof xray 2>/dev/null || true)" = "$pid" ] && cmp -s "$ROOT/links.txt" "$work/links" || return 1
 if [ "$count" -gt 1 ] && { [ "$chosen" != "$current" ] || [ "$pid" != "$oldpid" ] || [ "$forced" = 1 ]; };then
  /usr/bin/xray api bo --server=127.0.0.1:10085 -b auto-proxy "proxy-ru$(printf %02d "$chosen")" > "$work/api" 2>&1 || return 1
 fi
 if [ "$current" != "$chosen" ];then
  echo "$now" > /tmp/xray-smart-last-switch
  rm -f /tmp/xray-smart-better-node
 fi
 rm -f /tmp/xray-smart-miss
 echo "$chosen" > /tmp/xray-smart-active-node
 echo "$now" > /tmp/xray-smart-health-success;echo "$now" > /tmp/xray-smart-healthy
 rm -f "$ROOT/degraded";refresh_fw || return 1
 current=$chosen
}
best_ready(){
 best=0;delay=2147483647;i=1
 while [ "$i" -le "$count" ];do
  if [ -f "$work/value-$i" ];then read -r value < "$work/value-$i";if [ "$value" -lt "$delay" ];then best=$i;delay=$value;fi;fi
  i=$((i+1))
 done
 [ "$best" -gt 0 ]
}
if [ "$target" != 0 ]; then
 case "$target" in [1-9]|[1-5][0-9]|6[0-4]) ;; *) exit 2 ;; esac
 [ "$target" -le "$count" ] || abort_check 'Ключ больше не существует. Обнови список.'
 probe "$target"
 [ -f "$work/value-$target" ] || abort_check "Ключ №$target не прошёл проверку HTTPS. Переключение отменено."
 id=$(smart_id "$target")
 pauses=/tmp/xray-smart-pauses
 : > "$work/pauses"
 if [ -f "$pauses" ];then awk -v id="$id" -v now="$now" '$1!=id && $2>now' "$pauses" > "$work/pauses"; fi
 if apply "$target" 'выбор пользователя';then
  mv "$work/pauses" "$pauses"
  echo "Ключ №$target активен. Автопроверки продолжаются."
  exit 0
 fi
 abort_check 'Не удалось применить выбор. Проверь службу и перехват LAN.'
fi
if [ "$manual" = 1 ]; then
 [ "$count" -ge 2 ] || abort_check 'Добавь второй VLESS-ключ.'
 [ "$current" -gt 0 ] && [ "$pid" = "$oldpid" ] || abort_check 'Нет активного ключа. Дождись проверки.'
 previous_id=$(smart_id "$current")
 probe_pool
 wait
 best_ready || abort_check 'Нет доступной замены. Текущий ключ сохранён.'
 minutes=$(setting pause_minutes 30)
 now=$(date +%s)
 pauses=/tmp/xray-smart-pauses
 : > "$work/pauses"
 if [ -f "$pauses" ]; then awk -v now="$now" -v id="$previous_id" '$2>now && $1!=id' "$pauses" > "$work/pauses"; fi
 printf '%s %s\n' "$previous_id" "$((now+minutes*60))" >> "$work/pauses"
 old=$current
 if apply "$best" 'ручная смена'; then
  mv "$work/pauses" "$pauses"
  echo "Ключ №$best активен. Ключ №$old на паузе на $minutes мин."
  exit 0
 fi
 abort_check 'Не удалось применить переключение. Проверь службу и перехват LAN.'
fi
current_ok=no
if [ "$current" -gt 0 ] && [ "$pid" = "$oldpid" ];then
 probe "$current"
 [ ! -f "$work/value-$current" ] || current_ok=yes
fi
last_reserve=$(cat /tmp/xray-smart-reserve-last 2>/dev/null || echo 0)
if [ "$current_ok" = yes ] && [ $((now-last_reserve)) -lt "$reserve_interval" ];then
 apply "$current" 'узел отвечает' && exit 0
else
 probe_pool
 echo "$now" > /tmp/xray-smart-reserve-last
 # On failure/startup choose the first confirmed working candidate; no latency hopping within this round.
 if [ "$current_ok" != yes ];then
  round=0;selected=no
  while [ "$round" -lt $((8*((count+workers-1)/workers))) ];do
   if best_ready && apply "$best" 'отказ или запуск';then selected=yes;touch "$work/selected";break;fi
   [ "$(find "$work" -name 'done-*' | wc -l)" -lt "$count" ] || break
   sleep 1;round=$((round+1))
  done
  wait || true
  if [ "$selected" = yes ];then exit 0;fi
  if best_ready && apply "$best" 'отказ или запуск';then exit 0;fi
 else
  wait || true
  if best_ready;then
   current_delay=$(cat "$work/value-$current")
   last_switch=$(cat /tmp/xray-smart-last-switch 2>/dev/null || echo 0)
   if [ "$best" != "$current" ] && [ $((current_delay-delay)) -ge "$minimum" ] && [ $((delay*100)) -le $((current_delay*(100-percent))) ];then
    previous=$(cat /tmp/xray-smart-better-node 2>/dev/null || echo '0 0')
    previous_node=${previous%% *};rounds=${previous#* }
    if [ "$previous_node" = "$best" ];then rounds=$((rounds+1));else rounds=1;fi
    printf '%s %s\n' "$best" "$rounds" > /tmp/xray-smart-better-node
    if [ "$rounds" -ge "$stable" ] && [ $((now-last_switch)) -ge "$cooldown" ];then
     apply "$best" 'устойчиво быстрее' && exit 0
    fi
   else rm -f /tmp/xray-smart-better-node;fi
   apply "$current" 'узел отвечает' && exit 0
  fi
 fi
fi
# Keep the installed rules on API/firewall errors or a single failed round.
if best_ready || [ "$current_ok" = yes ];then
 printf '%s Не удалось применить выбранный узел. Перехват сохранён.\n' "$(date -Iseconds)" >> "$ROOT/manager.log"
 logger -t xray-smart 'Usable node, failed to apply selection. Retaining interception.'
 exit 1
fi
if nft list table ip xray_smart >/dev/null 2>&1;then
 if [ ! -f /tmp/xray-smart-miss ];then
  touch /tmp/xray-smart-miss
  echo 0 > /tmp/xray-smart-health-next
  exit 1
 fi
fi
rm -f /tmp/xray-smart-miss
rm -f /tmp/xray-smart-active-node /tmp/xray-smart-health-success /tmp/xray-smart-healthy
smart_detach
echo "$((now+active_interval))" > /tmp/xray-smart-health-next
printf '%s\n' "$pid" > /tmp/xray-smart-health-pid
[ -f "$ROOT/degraded" ] || printf '%s Ошибка выбора узла. Перехват отключён.\n' "$(date -Iseconds)" >> "$ROOT/manager.log"
touch "$ROOT/degraded"
logger -t xray-smart 'No usable node or API selection failed; interception released, DNS retained.'
exit 1
