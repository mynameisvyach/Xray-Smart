#!/bin/sh
# Shared helpers; no network or mutations when sourced.
# Shared mode selection for running data and isolated render candidates.
smart_source() {
    if [ "$#" = 0 ] && [ -f /etc/xray-smart/subscription.json ]; then
        echo subscription
    elif [ -s "${1:-/etc/xray-smart/profile.json}" ]; then
        jq -er 'if type!="array" then error("profile") elif length==0 then "keys"
            elif .[0].manualJSON==true then "json" else "subscription" end' "${1:-/etc/xray-smart/profile.json}"
    else
        echo keys
    fi
}
smart_profile_active() { [ "$(smart_source)" != keys ]; }

# Never remove a lock held by another live process or a legacy installer.
smart_try_lock() {
    xs_lock=$1
    if ! (umask 077; mkdir "$xs_lock") 2>/dev/null; then
        [ ! -L "$xs_lock" ] && [ -d "$xs_lock" ] || return 1
        for marker in "$xs_lock"/owner.*; do
            [ -f "$marker" ] || return 1
            owner_pid=${marker##*.}
            case "$owner_pid" in ''|*[!0-9]*) return 1;; esac
            [ ! -d "/proc/$owner_pid" ] || return 1
            rm "$marker" 2>/dev/null && rmdir "$xs_lock" 2>/dev/null || return 1
            break
        done
        (umask 077; mkdir "$xs_lock") 2>/dev/null || return 1
    fi
    touch "$xs_lock/owner.$$" || { rmdir "$xs_lock" 2>/dev/null || true; return 1; }
}
smart_health_lock() { smart_try_lock /tmp/xray-smart-health.lock; }
smart_health_unlock() {
    rm /tmp/xray-smart-health.lock/owner.$$ 2>/dev/null &&
        rmdir /tmp/xray-smart-health.lock 2>/dev/null || true
}

# nft transactions must serialize with each other, not with DNS or HTTPS probes.
smart_fw_lock() {
    xs_attempt=0
    while ! smart_try_lock /tmp/xray-smart-fw.lock;do
        xs_attempt=$((xs_attempt+1))
        [ "$xs_attempt" -lt 6 ] || return 1
        sleep 1
    done
}
smart_fw_unlock() {
    rm /tmp/xray-smart-fw.lock/owner.$$ 2>/dev/null &&
        rmdir /tmp/xray-smart-fw.lock 2>/dev/null || true
}

# Reserve capacity for forwarding. Go and shell probes share the same budget.
smart_workers() {
    awk -v live="${1:-0}" '
      /^processor[[:space:]]*:/ {cpu++}
      /^MemAvailable:/ {ram=$2}
      FILENAME=="/proc/loadavg" {load=$1}
      END {
        n=cpu>1?cpu-1:1
        if(n>6)n=6
        if(ram<98304 || (live && load>=cpu))n=1
        else if(ram<196608 && n>2)n=2
        else if(ram<393216 && n>4)n=4
        print n
      }' /proc/cpuinfo /proc/meminfo /proc/loadavg
}
smart_probes() {
    for sensor in /sys/class/thermal/thermal_zone*/temp;do
        [ -r "$sensor" ] && read -r temp < "$sensor" || continue
        if [ "$temp" -ge 75000 ] 2>/dev/null;then echo 1;return;fi
    done
    smart_workers 1
}
# Use an identity independent of slot and fragment. Keep temporary pauses in RAM.
smart_id() {
    digest_line=$(sed -n "${1}{s/#.*//;p;q;}" /etc/xray-smart/links.txt | sha256sum)
    echo "${digest_line%% *}"
}
smart_remaining() {
    [ -s /tmp/xray-smart-pauses ] || { echo 0; return; }
    awk -v id="$(smart_id "$1")" -v now="${smart_now:-$(date +%s)}" '$1==id && $2>now {s=$2-now} END {print s+0}' /tmp/xray-smart-pauses
}

smart_ports() {
    echo 0
    [ -s /etc/xray-smart/links.txt ] && [ -f /etc/xray-smart/enabled ] && smart_running || return 0
    smart_now=$(date +%s)
    if [ ! -s /tmp/xray-smart-pauses ] || ! awk -v n="$smart_now" '$2>n{ok=1;exit}END{exit !ok}' /tmp/xray-smart-pauses;then
        awk -v p="$(cat /tmp/xray-smart-active-node 2>/dev/null || echo 0)" 'NF && NR<=64 {if(NR==p)print 10840+NR;else rest[NR]=1} END{for(i=1;i<=64;i++)if(rest[i])print 10840+i}' /etc/xray-smart/links.txt
        return
    fi
    preferred=$(cat /tmp/xray-smart-active-node 2>/dev/null || echo 0)
    awk -v p="$preferred" 'NF && NR<=64 {if(NR==p)print NR;else rest[NR]=1} END{for(i=1;i<=64;i++)if(rest[i])print i}' /etc/xray-smart/links.txt |
    while read -r slot; do
        [ "$(smart_remaining "$slot")" -ne 0 ] || echo "$((10840+slot))"
    done
}
smart_get() {
    via=$1;shift
    if [ "$via" = 0 ]; then
        if [ "${XRAY_SUB_DUAL_STACK:-0}" != 1 ]; then set -- -4 "$@"; fi
        curl -q --proxy '' --noproxy '*' --proto '=https' --proto-redir '=https' -fsSL "$@"
    else
        curl -q --proxy '' --noproxy '' --socks5-hostname "127.0.0.1:$via" --proto '=https' --proto-redir '=https' -4 -fsSL "$@"
    fi
}
smart_apk() (
    unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY all_proxy NO_PROXY no_proxy
    apk "$@" && exit 0
    for via in $(smart_ports); do
        [ "$via" != 0 ] || continue
        proxy=http://127.0.0.1:$via
        HTTP_PROXY=$proxy HTTPS_PROXY=$proxy http_proxy=$proxy https_proxy=$proxy apk "$@" && exit 0
    done
    exit 1
)
smart_policy_ready() {
    ip rule show 2>/dev/null | grep -Eq '^167:.*fwmark 0x67(/0xffffffff)?[[:space:]]+lookup 167([[:space:]]|$)' &&
        ip route show table 167 2>/dev/null | grep -Eq '^local (default|0[.]0[.]0[.]0/0) dev lo([[:space:]]|$)'
}
smart_running() {
    ubus call service list '{"name":"xray-smart"}' 2>/dev/null |
        jq -e '.["xray-smart"].instances.main.running == true' >/dev/null 2>&1
}
smart_detach() (
    smart_fw_lock || return 1
    trap 'smart_fw_unlock' EXIT
    nft delete table ip xray_smart 2>/dev/null || true
    nft delete table ip6 xray_smart 2>/dev/null || true
    ip rule del pref 167 fwmark 0x67 lookup 167 2>/dev/null || true
    ip -6 rule del pref 167 fwmark 0x67 lookup 167 2>/dev/null || true
    rm -f /tmp/xray-smart-active-node /tmp/xray-smart-health-success /tmp/xray-smart-exclusions-active /tmp/xray-smart-health-next /tmp/xray-smart-health-pid /tmp/xray-smart-reserve-last /tmp/xray-smart-better-node /tmp/xray-smart-last-switch /tmp/xray-smart-healthy
)
smart_wait() {
    for attempt in 1 2 3 4 5 6 7 8 9 10; do
        smart_running && return 0
        sleep 1
    done
    return 1
}
# Bound files in place: preserve open writer descriptors and use only 64 KiB RAM.
smart_trim_log() {
    trim_path=$1
    [ -f "$trim_path" ] || return 0
    trim_size=$(wc -c < "$trim_path" 2>/dev/null) || return 0
    [ "$trim_size" -gt 262144 ] || return 0
    trim_tail=$(tail -c 65536 "$trim_path" 2>/dev/null) || return 0
    printf '%s\n' "$trim_tail" > "$trim_path" || return 1
    case "$trim_path" in
        */xray-smart-access.log) trim_kind=access ;;
        */xray-smart-error.log) trim_kind=errors ;;
        */xray-smart-web-action.log) trim_kind=action ;;
        */manager.log|*/xray-smart-manager.log) trim_kind=manager ;;
        *) return 0 ;;
    esac
    trim_epoch=/tmp/xray-smart-log-epoch-$trim_kind
    trim_old=$(cat "$trim_epoch" 2>/dev/null || echo 0)
    case "$trim_old" in ''|*[!0-9]*) trim_old=0 ;; esac
    printf '%s\n' "$((trim_old+1))" > "$trim_epoch" || true
}
smart_rotate_logs() {
    report_time=0
    [ ! -f /tmp/xray-smart-diagnostic.txt ] || report_time=$(stat -c %Y /tmp/xray-smart-diagnostic.txt 2>/dev/null || echo 0)
    if [ "$report_time" -gt 0 ] && [ $(( $(date +%s)-report_time )) -gt 900 ];then
        rm -f /tmp/xray-smart-diagnostic.txt /tmp/xray-smart-diagnostic.meta
    fi
    for trim_file in /tmp/xray-smart-access.log /tmp/xray-smart-error.log /tmp/xray-smart-manager.log; do
        smart_trim_log "$trim_file" || true
    done
}
smart_storage_ready() {
    smart_rotate_logs
    for storage_path in /tmp /etc/xray-smart; do
        storage_free=$(df -Pk "$storage_path" 2>/dev/null | awk 'END {print $4}')
        case "$storage_free" in ''|*[!0-9]*) echo "Не удалось проверить место: $storage_path" >&2; return 1 ;; esac
        if [ "$storage_free" -lt 1024 ]; then
            echo "Недостаточно места: $storage_path — $storage_free КБ свободно, нужно хотя бы 1024 КБ. Настройки не менялись." >&2
            return 1
        fi
    done
}

smart_timeout() {
    smart_seconds=$1;shift
    case "$smart_seconds" in ''|*[!0-9]*) return 2;;esac
    if command -v timeout >/dev/null 2>&1 && timeout 1 true >/dev/null 2>&1;then timeout "$smart_seconds" "$@";return $?;fi
    if busybox --list 2>/dev/null | grep -qx timeout;then busybox timeout "$smart_seconds" "$@";return $?;fi
    "$@" & smart_child=$!
    (sleep "$smart_seconds";kill -TERM "$smart_child" 2>/dev/null || exit 0;sleep 1;kill -KILL "$smart_child" 2>/dev/null || true) & smart_guard=$!
    smart_result=0;wait "$smart_child" || smart_result=$?
    kill "$smart_guard" 2>/dev/null || true
    wait "$smart_guard" 2>/dev/null || true
    return "$smart_result"
}
# The directory is published only after the pre-update files are durable.
# It survives /tmp loss and can be replayed if power fails during rollback.
smart_geo_recover() (
    base=/etc/xray-smart
    stage=$base/geo/.incoming
    old=$stage/recovery
    [ -d "$old" ] || return 0
    [ ! -L "$stage" ] && [ ! -L "$old" ] || return 1
    for kind in geosite geoip;do
        if [ -f "$stage/$kind.old" ];then
            mv -f "$stage/$kind.old" "$base/geo/$kind.dat" || return 1
        elif [ -f "$old/$kind.absent" ];then
            rm -f "$base/geo/$kind.dat" || return 1
        fi
    done
    for item in config.json routes.json categories.json geosite-catalog.json geoip-catalog.json pending-routes.json;do
        if [ -f "$old/$item" ];then
            cp -p "$old/$item" "$old/restore" && mv -f "$old/restore" "$base/$item" || return 1
        else
            rm -f "$base/$item" || return 1
        fi
    done
    sync
    mv "$old" "$stage/discard" || return 1
    rm -rf "$stage/discard"
    echo 'Ошибка обновления DAT. Восстановлены прежние базы и настройки.' >> "$base/manager.log"
)

# Use uptime, not wall time (NTP may change abruptly during boot).
smart_watchdog() (
    [ -f /etc/xray-smart/enabled ] && [ -s /etc/xray-smart/config.json ] || return 0
    prefix=/tmp/xray-smart-watchdog
    idle(){
        for operation in web-job manager-update update restore core; do
            [ ! -d "/tmp/xray-smart-$operation.lock" ] || return 1
        done
        [ -f /etc/xray-smart/enabled ]
    }
    idle || return 0
    read -r up rest < /proc/uptime || return 0
    now=${up%%.*}
    [ "$now" -gt 90 ] || return 0
    service=$(ubus call service list '{"name":"xray-smart"}' 2>/dev/null) || return 0
    pid=$(printf '%s' "$service" | jq -er 'select(type=="object")|.["xray-smart"].instances.main|if .running then (.pid // -1) else 0 end') || return 0
    case "$pid" in ''|*[!0-9]*) return 0;; esac
    if [ "$pid" -gt 0 ];then
        # The local gRPC listener may return a protocol error. Only a refused
        # connection or a timeout without any response counts as a failure.
        rc=0
        received=$(curl -q --proxy '' --noproxy '*' -s --connect-timeout 2 --max-time 3 -o /dev/null -w '%{size_download}' http://127.0.0.1:10085/) || rc=$?
        case "$rc:$received" in 7:0|28:0) ;; *) rm -f "$prefix-misses";return 0;; esac
    fi
    count=0;previous=-1
    if [ -s "$prefix-misses" ];then read -r previous count < "$prefix-misses" || count=0;fi
    [ "$previous" = "$pid" ] || count=0
    count=$((count+1))
    printf '%s %s\n' "$pid" "$count" > "$prefix-misses"
    [ "$count" -ge 3 ] || return 0
    if [ -s "$prefix-time" ];then
        read -r last < "$prefix-time" || last=0
        [ $((now-last)) -ge 900 ] || return 0
    fi
    smart_health_lock || return 0
    trap 'smart_health_unlock' EXIT
    idle || return 0
    if [ "$pid" -gt 0 ];then
        [ -d "/proc/$pid" ] && smart_running || return 0
    else
        smart_running && return 0
    fi
    echo "$now" > "$prefix-time"
    rm -f "$prefix-misses"
    outcome='перезапуск не выполнен'
    if XS_RELOAD=1 /etc/init.d/xray-smart restart && smart_wait;then outcome='служба запущена';fi
    echo "$(date -Iseconds) · три сбоя локальной проверки · $outcome" > "$prefix-last"
    cat "$prefix-last" >> /etc/xray-smart/manager.log
)

smart_profile_categories() {
    jq -cs '
        [.[] | if type=="array" then .[] else .profile[]? end |
          (.domain[]?,.ip[]?,.source[]?,.localIP[]?,
           (.resolver.servers[]?|objects|(.domains[]?,.expectIPs[]?,.unexpectedIPs[]?)),
           (.resolver.rules[]?|(.domain[]?,.ip[]?,.source[]?,.localIP[]?))) | strings | ascii_downcase |
          select(startswith("geosite:") or startswith("geoip:")) | split("@")[0] | split(":") |
          {k:.[0],v:(.[1]|ltrimstr("!"))}] |
        if any(.[];(.v|length>0 and length<=80 and (explode|all(.[];(.>=97 and .<=122) or (.>=48 and .<=57) or .==95 or .==33 or .==45))|not)) then error("invalid DAT name")
        else {geosite:([.[]|select(.k=="geosite")|.v]|unique),geoip:([.[]|select(.k=="geoip")|.v]|unique)} end' "$@"
}

# Only reclaim abandoned operations. An old directory alone is not proof of failure.
smart_reap_jobs() (
    for kind in manager-update core update restore web-job;do
        dir=/tmp/xray-smart-$kind.lock
        [ -d "$dir" ] && [ ! -L "$dir" ] || continue
        for marker in "$dir"/owner.*;do
            if [ -f "$marker" ];then
                pid=${marker##*.}
                case "$pid" in ''|*[!0-9]*) continue 2;;esac
                [ ! -d "/proc/$pid" ] || continue 2
            else
                # Older scripts have no PID. Allow for RPC startup and old installers.
                born=$(stat -c %Y "$dir" 2>/dev/null) || continue 2
                [ $(($(date +%s)-born)) -ge 180 ] || continue 2
            fi
            # A child may still be completing a write after its parent exits.
            for process in /proc/[0-9]*/cmdline;do
                if [ -r "${process%/*}/comm" ];then
                    read -r command_name < "${process%/*}/comm" || continue
                    case "$command_name" in sh|ash|busybox|dash|bash|*.sh|xray-smart*) ;; *) continue;;esac
                fi
                [ -r "$process" ] || continue
                args=$(tr '\000' ' ' < "$process" 2>/dev/null) || continue
                case "$args" in
                    *'/usr/libexec/xray-smart/'*'.sh '*)
                        case "$args" in *'/health.sh watchdog '*|*'/log-watch.sh '*|*'/status.sh '*) continue;;esac
                        continue 3;;
                    *'/tmp/xray-smart-runner.'*|*'/tmp/xray-smart-github.'*|*'/install.sh '*) continue 3;;
                esac
            done
            [ ! -f "$marker" ] || rm "$marker" 2>/dev/null || continue 2
            if [ "$kind" = web-job ];then rm -f /tmp/xray-smart-web-payload;fi
            if rmdir "$dir" 2>/dev/null;then
                echo "$(date -Iseconds) · снята прерванная операция $kind" >> /tmp/xray-smart-manager.log
                if [ "$kind" = web-job ];then
                    echo 'Ошибка: операция была прервана. Проверь состояние службы.' > /tmp/xray-smart-job-status
                fi
            fi
            break
        done
    done
)

# Import rollback data resides on the same filesystem as the live settings.
smart_import_files='import-seed profile.json subscription.json saved-subscription.json manual-links.txt manual-json.json dns.json health-settings.json exclusions.json links.txt routes.json pending-routes.json categories.json enabled degraded healthy config.json'
smart_import_commit() (
    root=/etc/xray-smart
    sync
    mv "$root/.restore-pending" "$root/.restore-done" || return 1
    sync
    rm -rf "$root/.restore-done" || true
)
smart_import_recover() (
    root=/etc/xray-smart
    old=$root/.restore-pending
    [ ! -L "$old" ] || return 1
    rm -rf "$root/.restore-done" "$root/.restore-prep" || return 1
    [ -d "$old" ] || return 0
    [ -f "$old/ready" ] || return 1
    for name in $smart_import_files;do
        if [ -f "$old/$name" ];then
            cp -p "$old/$name" "$old/replay" && mv -f "$old/replay" "$root/$name" || return 1
        else
            rm -f "$root/$name" || return 1
        fi
    done
    smart_import_commit || return 1
    echo 'Импорт прерван. Возвращены прежние настройки.' > "$root/restore-status"
)
