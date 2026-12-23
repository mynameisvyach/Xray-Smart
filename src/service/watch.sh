#!/bin/sh
. /usr/libexec/xray-smart/runtime.sh
tick=0
while :; do
    if [ "$tick" = 0 ];then smart_rotate_logs;fi
    tick=$(((tick+1)%6))
    # Skip most idle ticks without opening ubus, jq or the health lock.
    now=$(date +%s);due=0;last=0
    echo "$now" > /tmp/xray-smart-watch
    if [ -s /tmp/xray-smart-health-next ];then
        read -r due < /tmp/xray-smart-health-next || due=0
        [ ! -s /tmp/xray-smart-fw-time ] || read -r last < /tmp/xray-smart-fw-time || last=0
    elif [ -s /tmp/xray-smart-sub-fw ];then
        read -r last < /tmp/xray-smart-sub-fw || last=0
        due=$((last+15))
    fi
    if [ "$now" -ge "$due" ] || [ "$now" -lt "$last" ] || [ $((now-last)) -ge 15 ];then
        sh /usr/libexec/xray-smart/health.sh >/dev/null 2>&1 || true
    fi
    sleep 5
done
