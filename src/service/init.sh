#!/bin/sh /etc/rc.common
START=99
STOP=9
USE_PROCD=1
start_service() {
    . /usr/libexec/xray-smart/runtime.sh
    if [ ! -d /tmp/xray-smart-restore.lock ] && [ -d /etc/xray-smart/.restore-pending ];then
        smart_import_recover || { logger -t xray-smart 'Import rollback failed';return 1; }
    fi
    [ -f /etc/xray-smart/enabled ] || return 0
    if [ ! -d /tmp/xray-smart-update.lock ];then
        smart_geo_recover || { logger -t xray-smart 'DAT rollback failed';return 1; }
    fi
    procd_open_instance main
    procd_set_param command /usr/bin/xray run -c /etc/xray-smart/config.json
    procd_set_param env XRAY_LOCATION_ASSET=/etc/xray-smart/geo GOMAXPROCS="$(smart_workers)"
    procd_set_param respawn 3600 5 5
    procd_set_param stdout 1
    procd_set_param stderr 1
    procd_set_param file /etc/xray-smart/config.json
    procd_close_instance
    procd_open_instance logwatch
    procd_set_param command /bin/sh /usr/libexec/xray-smart/log-watch.sh
    procd_set_param respawn 3600 5 5
    procd_close_instance
}
stop_service() {
    if [ "${XS_RELOAD:-0}" = 1 ] && [ -f /etc/xray-smart/enabled ];then
        rm -f /tmp/xray-smart-exclusions-active /tmp/xray-smart-health-next /tmp/xray-smart-sub-fw
        return 0
    fi
    . /usr/libexec/xray-smart/runtime.sh
    smart_detach
}
