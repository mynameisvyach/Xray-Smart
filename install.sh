#!/bin/sh
# Xray Smart Attribution License 1.0
#
# Copyright (c) 2026 @mynameisvyach
# https://github.com/mynameisvyach/Xray-Smart
#
# Permission is granted free of charge to use, copy, modify, distribute,
# sublicense and sell this software, including as part of a commercial
# product or hosted service, subject to the following conditions.
#
# 1. Keep this copyright notice and the complete license in all copies
#    and substantial portions of the software, including modified versions.
#
# 2. When using the software, retain the following visible credit in its
#    user interface. If the software is used without a user interface,
#    keep the credit in its documentation or command-line help.
#
#    Xray Smart by @mynameisvyach
#    https://github.com/mynameisvyach/Xray-Smart
#
#    A clickable link on the author's name to the project satisfies the
#    URL requirement. For products or services offered to others, the
#    credit must be accessible to their users. Private use does not
#    require a public announcement or disclosure of network details.
#
# 3. Identify modified versions as modified. Do not imply endorsement by
#    the original author.
#
# This license covers the original Xray Smart code only. Third-party
# components and data remain subject to their own licenses.
#
# THE SOFTWARE IS PROVIDED AS IS, WITHOUT WARRANTY OF ANY KIND, EXPRESS
# OR IMPLIED, INCLUDING MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE
# AND NON-INFRINGEMENT. TO THE FULL EXTENT PERMITTED BY LAW, THE AUTHORS
# AND COPYRIGHT HOLDERS ARE NOT LIABLE FOR ANY CLAIM, DAMAGE OR OTHER
# LIABILITY ARISING FROM THE SOFTWARE OR ITS USE.
# https://github.com/mynameisvyach/Xray-Smart — see LICENSE for attribution terms.
set -eu
umask 077
ROOT=/etc/xray-smart
SYSTEM=/usr/libexec/xray-smart
CONF=/etc/xray-smart/config.json


remove_old_agent() {
    if [ -x /etc/init.d/xray-smart-agent ]; then
        /etc/init.d/xray-smart-agent disable >/dev/null 2>&1 || true
        /etc/init.d/xray-smart-agent stop >/dev/null 2>&1 || true
        if ubus call service list '{"name":"xray-smart-agent"}' 2>/dev/null |
           jq -e 'any(.["xray-smart-agent"].instances[]?; .running==true)' >/dev/null; then
            fail 'Не удалось остановить старый агент. Перезагрузи роутер и повтори обновление.'
        fi
    fi
    rm -f /etc/rc.d/S98xray-smart-agent /etc/rc.d/K08xray-smart-agent
    rm -f /etc/init.d/xray-smart-agent /tmp/xray-smart-control-core /tmp/xray-smart-control-transport
    rm -f "$SYSTEM/control.sh" "$SYSTEM/control-network.sh" "$SYSTEM/control-settings.uc" "$SYSTEM/control-loop.sh" \
        "$SYSTEM/remote-action.sh" "$SYSTEM/terminal.sh" "$SYSTEM/terminal-worker.sh" "$SYSTEM/manager-update.sh"
    rm -f "$ROOT/control.json" "$ROOT/control-auth.json" "$ROOT/control-sequence" "$ROOT/control-sequence.new" \
        "$ROOT/control-inflight.json" "$ROOT/control-result.json" "$ROOT/control-result.json.new" \
        "$ROOT/update-channel.json" "$ROOT/update-public.pem" "$ROOT/manager-update-status.json"
}
fail() { echo "ОШИБКА: $*" >&2; exit 1; }

progress() {
    printf '%s\n' "$*"
    if [ "${XRAY_LUCI_UPDATE:-0}" = 1 ]; then
        printf 'Обновление · %s\n' "$*" > /tmp/xray-smart-job-status
    fi
}

pkg_setup() (
    command -v apk >/dev/null 2>&1 || fail 'Для установщика нужен OpenWrt 25.12 с apk.'
    missing=''
    command -v xray >/dev/null 2>&1 || missing="$missing xray-core"
    command -v nft >/dev/null 2>&1 || missing="$missing nftables-json"
    command -v ip >/dev/null 2>&1 || missing="$missing ip-full"
    command -v jq >/dev/null 2>&1 || missing="$missing jq"
    command -v curl >/dev/null 2>&1 || missing="$missing curl"
    command -v ucode >/dev/null 2>&1 || missing="$missing ucode"
    apk info -e ucode-mod-fs >/dev/null 2>&1 || missing="$missing ucode-mod-fs"
    apk info -e rpcd-mod-ucode >/dev/null 2>&1 || missing="$missing rpcd-mod-ucode"
    command -v fw4 >/dev/null 2>&1 || missing="$missing firewall4"
    new_web=no
    if ! apk info -e luci-base >/dev/null 2>&1; then
        if [ -x /etc/init.d/nginx ] || [ -x /etc/init.d/lighttpd ]; then
            missing="$missing luci-base luci-mod-admin-full luci-theme-bootstrap"
        else
            missing="$missing luci-light"
            if [ ! -x /etc/init.d/uhttpd ]; then new_web=yes; fi
        fi
    fi
    apk info -e kmod-nft-tproxy >/dev/null 2>&1 || missing="$missing kmod-nft-tproxy"
    apk info -e kmod-nft-socket >/dev/null 2>&1 || missing="$missing kmod-nft-socket"
    if ! apk info -e dnsmasq >/dev/null 2>&1 && ! apk info -e dnsmasq-full >/dev/null 2>&1; then
        missing="$missing dnsmasq-full"
    fi
    # All installer jobs hold the manager lock. Remove interrupted package downloads only.
    for stale in /tmp/xray-smart-apks.??????; do
        if [ -d "$stale" ] && [ ! -L "$stale" ]; then rm -rf "$stale"; fi
    done
    [ -n "$missing" ] || { echo 'Все необходимые пакеты установлены.'; return 0; }
    echo "Скачиваю недостающие пакеты до изменения настроек:$missing"
    if [ -f "$SYSTEM/runtime.sh" ]; then . "$SYSTEM/runtime.sh"; fi
    if ! command -v smart_apk >/dev/null; then smart_apk() { apk "$@"; }; fi
    echo 'Обновляю индексы apk…'
    smart_apk update || fail 'Не удалось получить индексы пакетов. Проверь DNS и интернет.'
    smart_apk add --simulate $missing || fail 'Зависимости не подходят этому роутеру. Проверь репозитории apk.'
    echo 'Устанавливаю зависимости…'
    smart_apk add $missing || fail 'Установка зависимостей не завершилась.'
    if [ "$new_web" = yes ]; then
        /etc/init.d/uhttpd enable && /etc/init.d/uhttpd start || fail 'Не удалось запустить веб-интерфейс LuCI.'
    fi
)

ensure_assets() {
    mkdir -p "$ROOT/geo"
    # Generated templates are refreshed on upgrades; user links remain untouched.
    cat > "$ROOT/base-geo.json" <<'XRAY_BASE_GEO'
{
  "log": {
    "loglevel": "info",
    "access": "/tmp/xray-smart-access.log",
    "error": "/tmp/xray-smart-error.log"
  },
  "env": {
    "XRAY_LOCATION_ASSET": "/etc/xray-smart/geo/"
  },
  "inbounds": [
    {
      "tag": "lan-tproxy4",
      "listen": "127.0.0.1",
      "port": 15353,
      "protocol": "dokodemo-door",
      "settings": {
        "network": "tcp,udp",
        "followRedirect": true
      },
      "sniffing": {
        "enabled": true,
        "destOverride": [
          "http",
          "tls",
          "quic"
        ],
        "routeOnly": true
      },
      "streamSettings": {
        "sockopt": {
          "tproxy": "tproxy"
        }
      }
    },
    {
      "tag": "local-socks",
      "listen": "127.0.0.1",
      "port": 10808,
      "protocol": "socks",
      "settings": {
        "auth": "noauth",
        "udp": true
      }
    }
  ],
  "outbounds": [
    {
      "tag": "direct",
      "protocol": "freedom",
      "settings": {},
      "streamSettings": {
        "sockopt": {
          "mark": 2,
          "domainStrategy": "ForceIPv4"
        }
      }
    }
  ],
  "routing": {
    "domainStrategy": "IPOnDemand",
    "rules": []
  },
  "dns": {
    "servers": [
      "1.1.1.1",
      "8.8.8.8",
      "77.88.8.8"
    ],
    "queryStrategy": "UseIPv4",
    "tag": "bootstrap-dns"
  }
}
XRAY_BASE_GEO
    cat > "$ROOT/default-routes.json" <<'XRAY_ROUTES_DEFAULT'
{
  "version": 1,
  "fallback": "direct",
  "skipFallback": true,
  "direct": {
    "geosite": [],
    "geoip": [],
    "domains": [],
    "ips": []
  },
  "block": {
    "geosite": [],
    "geoip": [],
    "domains": [],
    "ips": []
  },
  "proxy": {
    "geosite": [
      "ru-blocked",
      "youtube",
      "tiktok",
      "telegram",
      "google",
      "google-gemini",
      "google-deepmind",
      "openai",
      "discord",
      "meta",
      "twitter"
    ],
    "geoip": [
      "ru-blocked",
      "ru-blocked-community",
      "telegram",
      "google",
      "twitter",
      "facebook"
    ],
    "domains": [
      "domain:youtube.com",
      "domain:googlevideo.com",
      "domain:ytimg.com",
      "domain:tiktok.com",
      "domain:tiktokcdn.com",
      "domain:telegram.org",
      "domain:t.me",
      "domain:google.com",
      "domain:gemini.google.com",
      "domain:openai.com",
      "domain:chatgpt.com",
      "domain:discord.com",
      "domain:facebook.com",
      "domain:instagram.com",
      "domain:x.com",
      "domain:twitter.com"
    ],
    "ips": []
  }
}
XRAY_ROUTES_DEFAULT
    if [ ! -s "$ROOT/routes.json" ]; then
        if [ -s "$ROOT/categories.json" ]; then
            ucode "$SYSTEM/routes.uc" normalize "$ROOT/categories.json" "$ROOT/routes.json"
        else
            cp "$ROOT/default-routes.json" "$ROOT/routes.json"
        fi
    fi
    for kind in geosite geoip; do
        [ -f "$ROOT/$kind-catalog.json" ] || printf '[]\n' > "$ROOT/$kind-catalog.json"
    done

}

ensure_links() {
    if grep -q '^vless://' "$ROOT/links.txt" 2>/dev/null; then
        chmod 600 "$ROOT/links.txt"
        [ -z "$(tail -c 1 "$ROOT/links.txt")" ] || printf '\n' >> "$ROOT/links.txt"
        return 0
    fi
    [ ! -s "$ROOT/links.txt" ] || ! grep -q "[^[:space:]]" "$ROOT/links.txt" || fail "Проверь links.txt"
    : > "$ROOT/links.txt"
    chmod 600 "$ROOT/links.txt"

}

param() {
    rest="&$query"
    case "$rest" in
      *"&$1="*) rest=${rest#*"&$1="}; value=${rest%%&*} ;;
      *) value='' ;;
    esac
}
get_param() { param "$1"; printf '%s' "$value"; }

decode_transport_field() {
    get_param "$1" | LC_ALL=C awk '
    BEGIN {hex="0123456789ABCDEF"}
    { for(i=1;i<=length($0);i++){
        c=substr($0,i,1)
        if(c=="%"){
            if(i+2>length)exit 1
            a=index(hex,toupper(substr($0,++i,1)))-1
            b=index(hex,toupper(substr($0,++i,1)))-1
            n=16*a+b
            if(a<0||b<0||n<32||n==127)exit 1
            c=sprintf("%c",n)
        }
        if(c~/[[:cntrl:]]/)exit 1
        printf "%s",c
    }}'
}

node_json() {
    index=$1
    link=$2
    case "$link" in vless://*@*'?'*) ;; *) fail "Некорректная VLESS-ссылка №$index";; esac
    url=${link#vless://}
    uuid=${url%%@*}
    url=${url#*@}
    endpoint=${url%%\?*}
    query=${url#*\?}
    query=${query%%\#*}
    host=${endpoint%:*}
    port=${endpoint##*:}
    param sni; sni=$value
    param pbk; pbk=$value
    param fp; fp=$value
    param sid; sid=$value
    if [ -z "$sid" ];then param shortId;sid=$value;fi
    param flow; flow=$value
    param security; security=$value
    param type; transport=$value
    param encryption; encryption=$value
    path='';authority='';stream_mode=''
    case "$transport" in
      tcp|raw|'') transport=tcp;;
      ws|grpc|httpupgrade|xhttp)
        [ -z "$flow" ] || fail "Узел $index: Vision требует TCP."
        if [ "$transport" = grpc ];then
            path=$(decode_transport_field serviceName) || fail "Узел $index: проверь serviceName."
            authority=$(decode_transport_field authority) || fail "Узел $index: проверь authority."
        else
            path=$(decode_transport_field path) || fail "Узел $index: проверь path."
            authority=$(decode_transport_field host) || fail "Узел $index: проверь host."
        fi
        param mode; stream_mode=$value
        case "$stream_mode" in ''|auto|multi|gun|stream-one|stream-up|packet-up) ;; *) fail "Узел $index: неизвестный mode.";;esac
        ;;
      *) fail "Узел $index: неподдерживаемый транспорт.";; esac
    case "$security" in tls|reality) ;; *) fail "Узел $index: требуется TLS или Reality.";; esac
    case "$flow" in xtls-rprx-vision|'') ;; *) fail "Узел $index: неизвестный flow.";; esac
    [ "${encryption:-none}" = none ] || fail "Узел $index: неизвестное шифрование."
    if [ "$security" = tls ];then
        sni=${sni:-$host}
        pbk='';sid=''
    fi
    fp=${fp:-chrome}
    [ "${#uuid}" = 36 ] || fail "Узел $index: неверный UUID"
    case "$uuid" in *[!a-fA-F0-9-]*) fail "Узел $index: неверный UUID";;esac
    case "$host" in ''|-*|*[!a-zA-Z0-9.-]*) fail "Узел $index: неверное имя сервера";;esac
    case "$port" in ''|*[!0-9]*|??????*) fail "Узел $index: неверный порт";;esac
    [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || fail "Узел $index: неверный порт"
    case "$sni" in ''|*[!a-zA-Z0-9.-]*) fail "Узел $index: неверный SNI";;esac
    if [ "$security" != tls ];then
        case "$pbk" in ''|*[!a-zA-Z0-9_-]*) fail "Узел $index: неверный publicKey";;esac
    fi
    case "$fp" in ''|*[!a-zA-Z0-9_-]*) fail "Узел $index: неверный fingerprint";;esac
    case "$sid" in *[!a-fA-F0-9]*) fail "Узел $index: неверный shortId";;esac
    jq -cn --arg net "$transport" --arg path "$path" --arg authority "$authority" --arg mode "$stream_mode" \
       --arg security "$security" --arg index "$index" --arg host "$host" --arg port "$port" \
       --arg uuid "$uuid" --arg flow "$flow" --arg sni "$sni" \
       --arg pbk "$pbk" --arg fp "$fp" --arg sid "$sid" '
      {tag:("proxy-ru" + (("0"+$index)[-2:])),protocol:"vless",
       settings:{address:$host,port:($port|tonumber),id:$uuid,encryption:"none",flow:$flow},
       streamSettings:({network:$net,security:$security,sockopt:{mark:2,domainStrategy:"ForceIPv4"}} +
          (if $net=="grpc" then {grpcSettings:{serviceName:$path,authority:$authority,multiMode:($mode=="multi")}}
           elif $net=="ws" then {wsSettings:{path:$path,host:$authority}}
           elif $net=="httpupgrade" then {httpupgradeSettings:{path:$path,host:$authority}}
           elif $net=="xhttp" then {xhttpSettings:{path:$path,host:$authority,mode:(if $mode=="" then "auto" else $mode end)}}
           else {} end) +
          (if $security=="tls" then {tlsSettings:{serverName:$sni,fingerprint:$fp}}
           else {realitySettings:{serverName:$sni,fingerprint:$fp,publicKey:$pbk,shortId:$sid}} end))}'
}

validate_links() {
    linkfile=$1
    [ -s "$linkfile" ] || fail 'Нет VLESS-ссылок в бэкапе.'
    node_count=$(awk 'END {print NR+0}' "$linkfile")
    [ "$node_count" -ge 1 ] && [ "$node_count" -le 64 ] ||
        fail 'Бэкап должен содержать от 1 до 64 VLESS-ссылок.'
    i=1
    while IFS= read -r link || [ -n "$link" ]; do
        [ -n "$link" ] || fail "Пустая ссылка №$i"
        node_json "$i" "$link" >/dev/null
        i=$((i+1))
    done < "$linkfile"
}

candidate() (
    . "$SYSTEM/runtime.sh"
    linkfile=$1
    routefile=$2
    assets=$3
    output=$4
    fallback=${5:-no}
    [ -s "$linkfile" ] || fail 'Нет ключей.'
    work=$(mktemp -d /tmp/xray-smart-render.XXXXXX)
    trap 'rm -rf "$work"' EXIT
    trap 'exit 1' INT TERM HUP
    profile=${XRAY_PROFILE_FILE:-$ROOT/profile.json}
    if [ -n "${XRAY_PROFILE_FILE:-}" ];then source_mode=$(smart_source "$profile") || return 1
    else source_mode=$(smart_source) || return 1;fi
    case "$source_mode" in
        subscription|keys|json)
            ucode "$SYSTEM/routes.uc" normalize "$routefile" "$work/routes.json" || return 1
            if [ "$source_mode" != keys ]; then
                jq '.mixed=true' "$work/routes.json" > "$work/mixed" && mv "$work/mixed" "$work/routes.json" || return 1
            fi ;;
        *) return 1 ;;
    esac
    nodes="$work/nodes.jsonl"
    : > "$nodes"
    i=1
    while IFS= read -r link || [ -n "$link" ]; do
        [ "$i" -le 64 ] || fail "Более 64 узлов"
        node_json "$i" "$link" >> "$nodes" || { rm -rf "$work"; return 1; }
        i=$((i+1))
    done < "$linkfile"
    has_geo=true
    [ "$fallback" != yes ] || has_geo=false
    if ! jq -c --slurpfile nodes "$nodes" --slurpfile routes "$work/routes.json" \
        --argjson node_count "$((i-1))" --argjson has_geo "$has_geo" --arg assets "$assets" \
        -f "$SYSTEM/routing.jq" "$ROOT/base-geo.json" > "$output"; then
        rm -rf "$work"; return 1
    fi
    # Legacy subscriptions without rules used an empty array, also found in manual backups.
    if [ -z "${XRAY_PROFILE_FILE:-}" ] && [ -f "$ROOT/subscription.json" ] &&
        { [ ! -s "$profile" ] || jq -e '.==[]' "$profile" >/dev/null; }; then
        echo '[{"defaultSlot":1,"strategy":"AsIs"}]' > "$work/legacy"
        profile=$work/legacy
    fi
    dnsfile=${XRAY_DNS_FILE:-$ROOT/dns.json}
    XS_DNS='{}'
    if [ -s "$dnsfile" ]; then
        XS_DNS=$(cat "$dnsfile")
        if [ ! -s "$profile" ];then echo '[]' > "$work/none";profile=$work/none;fi
    fi
    if [ -s "$profile" ]; then
        use_local=0
        if [ "$source_mode" = subscription ] && jq -e '.useLocalFallback==true' "$work/routes.json" >/dev/null;then use_local=1;fi
        XS_USE_LOCAL_FALLBACK="$use_local" XS_DNS="$XS_DNS" jq -ce --argjson count "$((i-1))" --slurpfile profile "$profile" -f "$SYSTEM/profile.jq" "$output" > "$work/profiled" &&
            mv "$work/profiled" "$output" || { rm -rf "$work";return 1; }
    fi
    chmod 600 "$output"
)

render() (
    . "$SYSTEM/runtime.sh"
    smart_storage_ready || return 1
    ensure_assets
    selected_file=${2:-$ROOT/routes.json}
    fallback=no
    if [ ! -f "$ROOT/geo/geosite.dat" ] && [ ! -f "$ROOT/geo/geoip.dat" ]; then
        fallback=yes
        echo 'DAT ещё не загружены: временно действуют только собственные домены и IP.'
    fi
    if [ -f "$ROOT/pending-routes.json" ] && [ "$selected_file" = "$ROOT/routes.json" ] && cmp -s "$selected_file" "$ROOT/pending-routes.json"; then fallback=yes; fi
    stage=$(mktemp -d /tmp/xray-smart-config.XXXXXX)
    trap 'rm -rf "$stage"' EXIT
    trap 'exit 1' HUP INT TERM
    if [ "$(smart_source "${XRAY_PROFILE_FILE:-$ROOT/profile.json}")" = subscription ];then
        ucode "$SYSTEM/routes.uc" categories "$selected_file" "$stage/local" mixed || return 1
        for kind in geosite geoip;do
            jq -c --arg k "$kind" '[.[$k][]?|ascii_upcase]' "$stage/local" > "$stage/wanted"
            [ "$(jq length "$stage/wanted")" -gt 0 ] || continue
            if ! ucode "$SYSTEM/geo-compact.uc" "$ROOT/geo/$kind.dat" /dev/null "$stage/wanted" "$stage/catalog" >/dev/null 2>&1;then
                fallback=yes
                pending_local=yes
                break
            fi
        done
    fi
    CANDIDATE=$stage/next.json
    candidate "$1" "$selected_file" "$ROOT/geo/" "$CANDIDATE" "$fallback" || fail 'Сборка конфигурации не удалась.'
    if [ "${pending_local:-no}" = yes ] && [ "$selected_file" = "$ROOT/routes.json" ];then cp "$selected_file" "$ROOT/pending-routes.json";fi
    if [ -f "$CONF" ] && cmp -s "$CONF" "$CANDIDATE" && smart_running && [ "${XRAY_SMART_UPDATER:-0}" != 1 ];then exit 0;fi
    GOMAXPROCS=1 XRAY_LOCATION_ASSET="$ROOT/geo" /usr/bin/xray run -test -c "$CANDIDATE" || {
        rc=$?
        echo "XRAY_TEST_RC=$rc" >&2
        fail 'Новый конфиг не прошёл проверку; прежний сохранён.'
    }
    if [ -f "$CONF" ] && cmp -s "$CONF" "$CANDIDATE";then exit 0;fi
    [ ! -f "$CONF" ] || cp -p "$CONF" "$stage/current.json"
    mv "$CANDIDATE" "$CONF"
    # A manager update applies service and config changes in one reload.
    if [ "${3:-}" != staged ] && [ -f "$stage/current.json" ] && smart_running; then
        if ! XS_RELOAD=1 /etc/init.d/xray-smart restart || ! smart_wait; then
            cp -p "$stage/current.json" "$CONF"
            XS_RELOAD=1 /etc/init.d/xray-smart restart || true
            fail 'Xray не запустился; рабочий конфиг возвращён.'
        fi
    fi
)

install_service() {
    cat > /etc/init.d/xray-smart <<'XRAY_SERVICE'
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
XRAY_SERVICE
    chmod 755 /etc/init.d/xray-smart
}

migrate_service() {
    /etc/init.d/xray-smart stop >/dev/null 2>&1 || true
    if [ -x /etc/init.d/xray ]; then
        /etc/init.d/xray stop >/dev/null 2>&1 || true
        /etc/init.d/xray disable >/dev/null 2>&1 || true
    fi
    # Adopt only manual processes using this manager's exact configuration path.
    for process in $(pidof xray 2>/dev/null || true); do
        cmd=$(tr '\000' ' ' < "/proc/$process/cmdline" 2>/dev/null || true)
        case " $cmd " in
            *' -c /etc/xray-smart/config.json '*|*' -config /etc/xray-smart/config.json '*) kill "$process" 2>/dev/null || true ;;
        esac
    done
    sleep 1
    install_service
}

install_fw() {
    cat > "$ROOT/firewall.sh" <<'XRAY_FIREWALL'
#!/bin/sh
# Safe to run repeatedly; keep firewall4 rules intact.
. /usr/libexec/xray-smart/runtime.sh
fw_error(){ echo "XS_FW: $1" >&2;exit 1; }
[ -f /etc/xray-smart/enabled ] || exit 0
if [ "${XRAY_APPLY_EXCLUSIONS:-0}" = 1 ];then
    smart_running || fw_error "Не удалось подтвердить запуск Xray."
else
    [ ! -f /etc/xray-smart/degraded ] || exit 0
    smart_running || exit 0
fi
# Don't install interception until a recent proxy check has succeeded.
LAST_OK=$(cat /tmp/xray-smart-healthy 2>/dev/null || echo 0)
NOW=$(date +%s)
[ "$LAST_OK" -gt 0 ] && [ "$NOW" -ge "$LAST_OK" ] &&
    [ $((NOW - LAST_OK)) -le 180 ] || nft list table ip xray_smart >/dev/null 2>&1 || { [ "${XRAY_APPLY_EXCLUSIONS:-0}" != 1 ] || exit 1;exit 0; }
if [ "${XRAY_EXCLUSIONS_ONLY:-0}" != 1 ] || [ ! -f /tmp/xray-smart-endpoints/4.nft ] || [ ! -f /tmp/xray-smart-endpoints/6.nft ]; then
    sh /usr/libexec/xray-smart/endpoints.sh || fw_error "Не удалось получить адреса серверов VPN."
fi
FW_CANDIDATE=$(mktemp /tmp/xray-smart-fw.XXXXXX) || exit 1
fw_owned=no
fw_cleanup(){
    [ "$fw_owned" != yes ] || smart_fw_unlock
    rm -f "$FW_CANDIDATE" "$FW_CANDIDATE.4" "$FW_CANDIDATE.6"
}
trap fw_cleanup EXIT
trap 'exit 1' HUP INT TERM
# set_exclusions already owns the transaction through commit or rollback.
if [ "${XRAY_APPLY_EXCLUSIONS:-0}" = 1 ];then
    case "${XRAY_FW_OWNER:-}" in ''|*[!0-9]*) fw_error "Нет владельца операции LAN.";; esac
    [ -f "/tmp/xray-smart-fw.lock/owner.$XRAY_FW_OWNER" ] || fw_error "Прервана операция LAN."
else
    smart_fw_lock || fw_error "Занята запись правил LAN."
    fw_owned=yes
    [ -f /etc/xray-smart/enabled ] && [ ! -f /etc/xray-smart/degraded ] && smart_running || exit 0
fi
rules=$(ip rule show) || exit 1
if printf '%s\n' "$rules" | grep -q '^167:'; then
    printf '%s\n' "$rules" | grep -Eq '^167:.*fwmark 0x67(/0xffffffff)?[[:space:]]+lookup 167([[:space:]]|$)' || exit 1
else
    ip rule add fwmark 0x67 lookup 167 pref 167 || exit 1
fi
ip route replace local default dev lo table 167 || exit 1
# Remove policy routing from older Xray Smart installs: IPv6 is blocked for LAN.
ip -6 rule del pref 167 fwmark 0x67 lookup 167 2>/dev/null || true
LAN_IF=$(ubus call network.interface.lan status 2>/dev/null | jq -r '.l3_device // .device // empty')
[ -n "$LAN_IF" ] || LAN_IF=$(uci -q get network.lan.device || echo br-lan)
case "$LAN_IF" in ''|*[!a-zA-Z0-9_.:-]*) exit 1 ;; esac

ucode /usr/libexec/xray-smart/devices.uc rules 4 > "$FW_CANDIDATE.4" || fw_error "Не удалось собрать исключения IPv4."
ucode /usr/libexec/xray-smart/devices.uc rules 6 > "$FW_CANDIDATE.6" || fw_error "Не удалось собрать исключения IPv6."
{
 nft list table ip xray_smart >/dev/null 2>&1 && echo "delete table ip xray_smart" || true
 nft list table ip6 xray_smart >/dev/null 2>&1 && echo "delete table ip6 xray_smart" || true
 cat <<NFT
table ip xray_smart {
 chain lan {
  type filter hook prerouting priority mangle; policy accept;
  iifname != "$LAN_IF" return
$(cat "$FW_CANDIDATE.4")
  ct mark & 0x20000000 != 0 counter return
$(cat /tmp/xray-smart-endpoints/4.nft)
$(if jq -e 'any(.outbounds[]?;.tag=="xs-dns-out")' /etc/xray-smart/config.json >/dev/null;then echo '  meta l4proto { tcp, udp } th dport 53 counter tproxy to 127.0.0.1:15353 meta mark set 0x67 accept';echo '  meta l4proto { tcp, udp } th dport 53 counter drop';fi)
  ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/4, 240.0.0.0/4 } return
  meta l4proto { tcp, udp } counter tproxy to 127.0.0.1:15353 meta mark set 0x67 accept
  meta l4proto { tcp, udp } counter drop
 }
}
table ip6 xray_smart {
 chain lan {
  type filter hook prerouting priority mangle; policy accept;
  iifname != "$LAN_IF" return
$(cat "$FW_CANDIDATE.6")
  ct mark & 0x20000000 != 0 counter return
$(cat /tmp/xray-smart-endpoints/6.nft)

  ip6 daddr { ::1/128, fc00::/7, fe80::/10, ff00::/8 } return
  counter drop
 }
}
NFT
} > "$FW_CANDIDATE"
nft -c -f "$FW_CANDIDATE" || fw_error "nftables отклонил правила при проверке."
nft -f "$FW_CANDIDATE" || fw_error "nftables не применил правила."
{ cat "$FW_CANDIDATE.4" "$FW_CANDIDATE.6" /tmp/xray-smart-endpoints/4.nft /tmp/xray-smart-endpoints/6.nft; } | sha256sum | cut -d ' ' -f1 > /tmp/xray-smart-exclusions-active
XRAY_FIREWALL
    chmod 700 "$ROOT/firewall.sh"
    uci -q delete firewall.xray_smart || true
    uci set firewall.xray_smart=include
    uci set firewall.xray_smart.type=script
    uci set firewall.xray_smart.path="$ROOT/firewall.sh"
    uci set firewall.xray_smart.fw4_compatible=1
    uci commit firewall
}

install_components() {
    mkdir -p "$SYSTEM" "$ROOT"
    chmod 700 "$ROOT" "$SYSTEM"
    # Logs belong in RAM, not in the limited overlay. Keep a small legacy tail.
    if [ -f "$ROOT/manager.log" ] && [ ! -L "$ROOT/manager.log" ]; then
        saved_log=$(tail -c 65536 "$ROOT/manager.log" 2>/dev/null || true)
        printf '%s\n' "$saved_log" > /tmp/xray-smart-manager.log
        rm -f "$ROOT/manager.log"
    fi
    [ -f /tmp/xray-smart-manager.log ] || : > /tmp/xray-smart-manager.log
    ln -sf /tmp/xray-smart-manager.log "$ROOT/manager.log"
    cat > "$SYSTEM/runtime.sh" <<'XRAY_RUNTIME'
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
XRAY_RUNTIME
    cat > "$SYSTEM/log-watch.sh.new" <<'XRAY_LOG_WATCH'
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
XRAY_LOG_WATCH
    chmod 700 "$SYSTEM/log-watch.sh.new"
    mv -f "$SYSTEM/log-watch.sh.new" "$SYSTEM/log-watch.sh"
    cat > "$SYSTEM/diagnostics.sh" <<'XRAY_DIAGNOSTICS'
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

XRAY_DIAGNOSTICS
    chmod 700 "$SYSTEM/diagnostics.sh"
    cat > "$SYSTEM/devices.uc" <<'XRAY_DEVICES'
'use strict';
import {readfile,writefile} from 'fs';
let op=ARGV[0];
function clean_name(value){
 let text=trim(value||'');if(!length(text))return '';
 let name=substr(text,0,80);
 if(match(name,/[[:cntrl:]]/))die('Имя содержит непечатаемые символы');
 return name;
}
function discover(){
 let clients=[];let leases=readfile('/tmp/dhcp.leases')||'';
 for(let line in split(leases,'\n')){let v=split(trim(line),/[[:space:]]+/);if(length(v)>=4 && (v[0]=='0'||int(v[0])>time()) && match(v[1],/^([a-fA-F0-9]{2}:){5}[a-fA-F0-9]{2}$/))push(clients,{mac:lc(v[1]),ip:v[2],hostname:v[3]=='*'?'':v[3],label:v[3]=='*'?'':v[3]});}
 return clients;
}
if(op=='validate'){
 let raw=readfile(ARGV[1]);if(!raw||length(raw)>20000)die('Неверный список устройств');
 let input=json(raw);if(type(input)!='array'||length(input)>64)die('До 64 исключений');
 let result=[];let clients=discover();let existing=json(readfile('/etc/xray-smart/exclusions.json')||'[]');
 for(let row in input){
  if(type(row)!='object')die('Неверное устройство');
  let id=lc(trim(row.id||''));
  if(index(id,'vpn:')==0){
   let fields=split(id,':');
   if(length(fields)!=4||!match(fields[1],/^(tcp|udp)$/)||!match(fields[2],/^[a-z0-9][a-z0-9.-]{0,252}$/)||!match(fields[3],/^[1-9][0-9]{0,4}$/)||int(fields[3])>65535)die('Проверь адрес VPN');
   let until=row.until??0;
   if(type(until)!='int'||until<0||until>2147483647)die('Неверный срок');
   push(result,{id:id,label:clean_name(row.hostname||row.label||'VLESS'),until:until,ip:fields[2]+':'+fields[3],mac:fields[1]});
   continue;
  }
  let cidr=index(id,'/')>=0;
  if(!match(id,/^([a-f0-9]{2}:){5}[a-f0-9]{2}$/)){
   let parts=split(id,'/');
   if(length(parts)>2||(length(parts)==2&&(!match(parts[1],/^(0|[1-9][0-9]?)$/)||int(parts[1])>32)))die('Нужен MAC, IPv4 или IPv4/CIDR');
   let oct=split(parts[0],'.');if(length(oct)!=4)die('Нужен MAC, IPv4 или IPv4/CIDR');
   for(let x in oct)if(!match(x,/^(0|[1-9][0-9]{0,2})$/)||int(x)>255)die('Неверный IP');
  }
  let until=row.until??0;if(type(until)!='int'||until<0||until>2147483647)die('Неверный срок');
  let old={};
  for(let previous in existing)if(previous.id==id){old=previous;break;}
  let found={};for(let c in clients)if(c.mac==id||c.ip==id){found=c;break;}
  let label=clean_name(row.hostname||row.label||old.hostname||old.label||found.hostname||'');
  if(label==id)label=clean_name(found.hostname||'');
  push(result,{id:id,label:label,hostname:label,ip:index(id,':')<0?id:(found.ip||row.ip||old.ip||''),mac:cidr?'':(found.mac||row.mac||old.mac||''),until:until});
 }
 if(writefile(ARGV[2],result)==null)die('Нет места');
}else if(op=='rules'){
 let rows=json(readfile('/etc/xray-smart/exclusions.json')||'[]');let now=time();let leases=discover();
 for(let row in rows){if(row.until>0&&row.until<=now)continue;
  if(index(row.id,'vpn:')==0)continue;
  let ipv4=index(row.id,':')<0;
  if(ARGV[1]=='4'&&ipv4)print('  ip saddr '+row.id+' counter return\n');
  else if(!ipv4){
   print('  ether saddr '+row.id+' counter return\n');
   // Only a current lease may supply a second match for bridged clients.
   if(ARGV[1]=='4')for(let client in leases){
    if(client.mac!=row.id||!match(client.ip,/^([0-9]{1,3}[.]){3}[0-9]{1,3}$/))continue;
    let valid=true;for(let part in split(client.ip,'.'))if(int(part)>255)valid=false;
    if(valid)print('  ip saddr '+client.ip+' counter return\n');
   }
  }
 }
}else if(op=='list'){
 let clients=discover();let rows=json(readfile('/etc/xray-smart/exclusions.json')||'[]');
 for(let row in rows){
  let found={};for(let c in clients)if(c.mac==row.id||c.ip==row.id){found=c;break;}
  row.hostname=row.hostname||((row.label&&row.label!=row.id)?row.label:'')||found.hostname||'';
  row.label=row.hostname;row.ip=found.ip||row.ip||'';row.mac=found.mac||row.mac||'';
 }
 print({clients:clients,exclusions:rows,now:time()});
}else die('Неизвестное действие');
XRAY_DEVICES
    [ -f "$ROOT/exclusions.json" ] || echo '[]' > "$ROOT/exclusions.json"
    # Migration: one management journal, preserving bounded old panel tail.
    if [ -f /tmp/xray-smart-web-action.log ] && [ ! -L /tmp/xray-smart-web-action.log ]; then
        tail -c 65536 /tmp/xray-smart-web-action.log >> /tmp/xray-smart-manager.log
    fi
    ln -sf /tmp/xray-smart-manager.log /tmp/xray-smart-web-action.log
    cat > "$SYSTEM/routes.uc" <<'XRAY_ROUTES_UC'
// Normalize routing settings. Regex belongs to ucode, not optional jq Oniguruma.
import { readfile, writefile } from 'fs';
if (length(ARGV) != 3 && !(length(ARGV) == 4 && ARGV[0] == 'categories' &&
    (ARGV[3] == '' || ARGV[3] == 'mixed')))
    die('Usage: routes.uc normalize|categories input output [mixed]');
let raw = readfile(ARGV[1]);
if (!raw || length(raw) > 32768) die('Маршруты пустые или больше 32 КБ');
let input = json(raw);
let empty = { geosite:[], geoip:[], domains:[], ips:[] };
if (type(input) != 'object') die('Нужен JSON-объект маршрутов');
// v1 category-only settings remain importable as proxy rules.
if (type(input.geosite) == 'array' && type(input.geoip) == 'array')
    input = { version:1, block:empty, direct:empty,
              proxy:{ geosite:input.geosite, geoip:input.geoip, domains:[], ips:[] } };
if (input.version != 1) die('Неизвестная версия маршрутов');
let fallback = input.fallback ?? 'direct';
if (index(['direct','proxy','block'], fallback) < 0) die('Неверный маршрут для трафика без совпадений');
let result = { version:1, fallback:fallback };
// Preserve older overlapping rules until the user saves the new layout.
if (input.skipFallback == true) result.skipFallback = true;
if (input.useLocalFallback == true) result.useLocalFallback = true;
let requested = { geosite:[], geoip:[] };
let assigned={domains:[],ips:[],geosite:[],geoip:[]};
for (let action in ['block','direct','proxy']) {
    let group = input[action];
    if (type(group) != 'object') die('Нет группы ' + action);
    result[action] = {};
    for (let kind in ['geosite','geoip','domains','ips']) {
        let list = group[kind];
        if (type(list) != 'array' || length(list) > (kind == 'geosite' || kind == 'geoip' ? 40 : 256))
            die('Неверный список ' + action + '.' + kind);
        let values = [];
        for (let value in list) {
            if (type(value) != 'string') die('Ожидалась строка в ' + action + '.' + kind);
            value = lc(trim(value));
            if (match(value, /[[:space:]]/)) die('Пробел или перенос строки внутри адреса/категории');
            if (kind == 'geosite' || kind == 'geoip') {
                if (!match(value, /^[a-z0-9_!-]{1,80}$/)) die('Неверная категория: ' + value);
                if (index(requested[kind], value) < 0) push(requested[kind], value);
            }
            else if (kind == 'domains') {
                if (substr(value,0,2) == '*.') value = substr(value,2);
                let domain = replace(value, /^(domain:|full:)/, '');
                if (length(domain) < 1 || length(domain) > 253 ||
                    !match(domain, /^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$/) || index(domain,'..') >= 0)
                    die('Неверный домен: ' + value + '. Вводи домен без https:// и пути');
                if (!match(value, /^(domain:|full:)/)) value = 'domain:' + domain;
            }
            else {
                let bits = split(value, '/');
                let octets = split(bits[0], '.');
                if (length(bits)>2 || length(octets)!=4) die('Нужен IPv4 или IPv4/CIDR: ' + value);
                for (let octet in octets)
                    if (!match(octet,/^(0|[1-9][0-9]{0,2})$/) || int(octet)>255)
                        die('Неверный IPv4: ' + value);
                if (length(bits)==2 && (!match(bits[1],/^(0|[1-9][0-9]?)$/) || int(bits[1])>32))
                    die('Неверная маска IPv4: ' + value);
            }
            if (index(assigned[kind],value)<0) {push(values,value);push(assigned[kind],value);}
        }
        result[action][kind] = values;
    }
}
if (length(requested.geosite)>100 || length(requested.geoip)>100)
    die('Можно выбрать не больше 100 разных категорий каждого вида');
// Do not modify the saved selection or backups.
if (ARGV[0] == 'categories' && ARGV[3] != 'mixed' && (fallback == 'proxy' || result.skipFallback)) {
    for (let kind in ['geosite','geoip'])
    {
        requested[kind] = [];
        for (let action in ['block','direct','proxy']) {
            if (action == fallback) continue;
            for (let code in result[action][kind]) push(requested[kind],code);
        }
    }
}
if (ARGV[0] != 'normalize' && ARGV[0] != 'categories') die('Неизвестная операция');
if (writefile(ARGV[2], ARGV[0]=='normalize' ? result : requested) == null) die('Не удалось записать маршруты');
XRAY_ROUTES_UC
    cat > "$SYSTEM/profile.jq" <<'XRAY_PROFILE'
# Treat profile data and restored backups as untrusted.
def duration:
  type=="string" and length>0 and length<=32 and
  (explode|all(.[];(.>=48 and .<=57) or .==46 or .==104 or .==109 or .==115 or .==117 or .==110));
def validLoad:
  type=="object" and (keys-["expected","maxRTT","tolerance","baselines","costs"]|length)==0 and
  (.expected==null or (.expected|type=="number" and .==floor and .>=0 and .<=65535)) and
  (.maxRTT==null or (.maxRTT|duration)) and
  (.tolerance==null or (.tolerance|type=="number" and .>=0 and .<=1)) and
  (.baselines==null or (.baselines|type=="array" and length<=64 and all(.[];duration))) and
  (.costs==null or (.costs|type=="array" and length<=64 and all(.[];
    type=="object" and (keys-["regexp","match","value"]|length)==0 and .regexp==false and
    (.match|type=="string" and startswith("proxy-ru") and length==10 and (.[8:]|explode|all(.[];.>=48 and .<=57))) and
    (.value|type=="number" and .>=0))));
def safeChain($gs):
  def walkNext($seen):
    . as $n | if .==null then true
    elif type!="number" or .!=floor or .<0 or .>=($gs|length) or ($seen|index($n))!=null then false
    else $gs[$n].next|walkNext($seen+[$n]) end;
  ($gs|length)<=64 and all(range(0;($gs|length));walkNext([]));
def clean: type=="string" and length>0 and length<=1024 and (explode|all(.[];.>=32 and .!=127)) and
  (ascii_downcase | (startswith("ext:") or startswith("ext-ip:") or startswith("ext-domain:") or startswith("ext+"))|not);
# Bound the profile by bytes at import. Check every item without truncating long match lists.
def fields($total):
  type=="object" and ((keys-["slot","domain","ip","network","port","protocol","source","sourcePort","localIP","localPort","attrs","dnsTarget"])|length)==0 and
  (.slot|type=="number" and .==floor and .>=(-1-$total) and .<=$count) and
  (.dnsTarget==null or (.dnsTarget==true and .slot==0)) and
  (.localPort==null or (.localPort|type=="string" and length>0 and length<=128 and (explode|all(.[];(.>=48 and .<=57) or .==44 or .==45)))) and
  (.attrs==null or (.attrs|type=="object" and length>0 and length<=32 and all(to_entries[];(.key|clean) and (.value|clean)))) and
  (has("localIP") or has("localPort") or has("attrs") or has("domain") or has("ip") or has("network") or has("port") or has("protocol") or has("source") or has("sourcePort")) and
  ([.domain,.ip,.source,.localIP,.protocol]|all(.[];.==null or (type=="array" and length>0 and all(.[];clean)))) and
  (.sourcePort==null or (.sourcePort|tostring|length>0 and length<=128 and (explode|all(.[];(.>=48 and .<=57) or .==44 or .==45)))) and
  (.network==null or .network=="tcp" or .network=="udp" or .network=="tcp,udp" or .network=="udp,tcp") and
  (.port==null or (.port|tostring|length>0 and length<=128 and (explode|all(.[];(.>=48 and .<=57) or .==44 or .==45))));
def tag:
  if .==0 then "block" elif . == -1 then "direct" else "proxy-ru"+(("0"+tostring)[-2:]) end;
def numeric: length>0 and (explode|all(.[];.>=48 and .<=57));
def ip4: split(".") | length==4 and all(.[];length<=3 and numeric and (length==1 or (startswith("0")|not)) and tonumber<=255);
def addr:
  type=="string" and length<=512 and
  (ip4 or (startswith("tcp://") and (.[6:]|ip4)) or
   (startswith("https://") and (.[8:]|split("/") as $a |
     ($a|length)>1 and ($a[0]|length>0 and contains(".") and
       (explode|all(.[];(.>=48 and .<=57) or (.>=65 and .<=90) or (.>=97 and .<=122) or .==45 or .==46))) and
     (explode|all(.[];.>32 and .<127 and .!=64 and .!=35 and .!=92)))));
def safeServer:
  if type=="string" then addr
  else type=="object" and (.address|addr) and
    (keys-["address","port","domains","expectIPs","unexpectedIPs","skipFallback","queryStrategy","disableCache","tag"]|length)==0 and
    (.port==null or (.port|type=="number" and .==floor and .>=1 and .<=65535)) and
    ([.domains,.expectIPs,.unexpectedIPs]|all(.[];.==null or (type=="array" and all(.[];clean)))) and
    ([.tag,.queryStrategy]|all(.[];.==null or clean)) and
    ([.skipFallback,.disableCache]|all(.[];.==null or type=="boolean"))
  end;
def configureDNS($opts;$m):
  ($opts.mode // "default") as $mode |
  if ($opts|type!="object" or (keys-["mode","capture","servers"]|length)>0) or
     (["default","custom","profile"]|index($mode))==null or
     ($opts.capture!=null and ($opts.capture|type)!="boolean") or
     ($opts.servers!=null and ($opts.servers|type!="array" or length>8 or any(.[];addr|not))) or
     ($mode=="custom" and ($opts.servers|length)==0) then error("XS_DNS") else . end |
  (if $mode=="profile" then $m.resolver else null end) as $d |
  (if $mode=="custom" then .dns.servers=$opts.servers
   elif $d!=null then
     if ($d|type!="object" or (keys-["servers","tag","hosts","queryStrategy","disableCache","disableFallback","disableFallbackIfMatch","rules"]|length)>0) or
        ($d.servers|type!="array" or length<1 or length>32 or any(.[];safeServer|not)) or
        ($d.hosts!=null and ($d.hosts|type!="object" or any(to_entries[];(.key|clean|not) or
         (.value|if type=="array" then any(.[];clean|not) else clean|not end)))) or
        ([$d.tag,$d.queryStrategy]|any(.[]; .!=null and (clean|not))) or
        ([$d.disableCache,$d.disableFallback,$d.disableFallbackIfMatch]|any(.[];.!=null and type!="boolean")) or
        ($d.rules|type!="array" or length>512) then error("XS_DNS_PROFILE") else . end |
     ([$d.tag,($d.servers[]|objects|.tag)]|map(strings)|unique) as $tags |
     def mapped: . as $t|($tags|index($t)) as $i|if $i==null then error("XS_DNS_TAG") else "xs-resolver-"+($i|tostring) end;
     .dns=($d|del(.rules)|.tag=(if .tag then .tag|mapped else "xs-resolver" end)|
       .servers|=map(if type=="object" and .tag!=null then .tag|=mapped else . end)) |
     .routing.rules=([$d.rules[]|
       if (.inboundTag|type!="array" or length==0) or .dnsTarget!=null or
          (del(.inboundTag)|fields($m.groups|length)|not) then error("XS_DNS_RULE") else . end |
       .inboundTag|=map(mapped)|.slot as $n|del(.slot)|.type="field"|
       if $n < -1 then .balancerTag=("profile-"+((-2-$n)|tostring)) else .outboundTag=($n|tag) end] +
       [{type:"field",inboundTag:([.dns.tag,(.dns.servers[]|objects|.tag|strings)]|unique),outboundTag:($m.defaultSlot|tag)}] +
       [.routing.rules[]|select(.inboundTag!=["bootstrap-dns"])]) |
     (.outbounds[]|select(.protocol=="vless")|.streamSettings.sockopt.domainStrategy)="AsIs"
   else . end) |
  if any(.dns.servers[]?; (if type=="object" then .address else . end)|strings|startswith("https://")) then
    (.outbounds[]|select(.tag=="direct")|.streamSettings.sockopt.domainStrategy)="AsIs"
  else . end |
  if $opts.capture==true then
    .outbounds+=[{tag:"xs-dns-out",protocol:"dns",settings:{rules:[{qType:"1,28",action:"hijack"},{action:"return",rCode:0}]}}] |
    .routing.rules=[{type:"field",inboundTag:["lan-tproxy4"],port:"53",network:"tcp,udp",outboundTag:"xs-dns-out"}]+.routing.rules
  else . end;
$profile[0] as $input |
if ($profile|length)!=1 or ($input|type)!="array" then error("profile")
elif ($input|length)==0 then .
else
  ($input[0]|has("defaultSlot")) as $modern |
  (if $modern then $input[0] else {defaultSlot:1,strategy:"AsIs"} end) as $meta |
  (if $modern then $input[1:] else $input end) as $rules |
  ($meta.groups // []) as $groups |
  if ($rules|length)>512 then error("XS_RULE_LIMIT")
  elif ($groups|type)!="array" or (safeChain($groups)|not) then error("XS_GROUPS")
  elif any($rules[];fields($groups|length)|not) then
    error("XS_RULE_"+(first(range(0;($rules|length)) as $i | select($rules[$i]|fields($groups|length)|not) | ($i+1)|tostring)))
  elif
     (($groups|length)>0 and all($groups[];(.members|length)==0)) or
     any($groups[];(.kind!="random" and .kind!="roundRobin" and .kind!="leastPing" and .kind!="leastLoad") or
       (.settings!=null and (.kind!="leastLoad" or (.settings|validLoad|not))) or
       (.next!=null and .fallback!=null) or
       (.fallback!=null and (.fallback|type!="number" or .!=floor or .< -1 or .>$count)) or
       ((.members|length)==0 and (.kind!="leastLoad" or .fallback!=0)) or (.members|type!="array" or length>$count or any(.[];type!="number" or .!=floor or .<1 or .>$count))) or
     any($rules[];.slot < -1 and ($groups[-2-.slot].members|length)==0) or
     ($meta.defaultSlot|type!="number" or .!=floor or .< -1 or .>$count) or
     (["AsIs","IPIfNonMatch","IPOnDemand"]|index($meta.strategy))==null then error("profile")
  else
    [.routing.rules[]|select(.inboundTag==null)] as $local |
    ($meta.defaultSlot|tag) as $first |
    .outbounds |= (map(select(.tag==$first))+map(select(.tag!=$first))) |
    del(.routing.balancers) |
    (if ($groups|length)>0 then
       .routing.balancers=[range(0;($groups|length)) as $n |
         select(($groups[$n].members|length)>0) |
         {tag:("profile-"+($n|tostring)),strategy:({type:$groups[$n].kind}+
           (if $groups[$n].settings!=null then {settings:$groups[$n].settings} else {} end)),selector:[$groups[$n].members[]|tag]}+
         (if $groups[$n].next!=null then
            {fallbackTag:(if ($groups[$groups[$n].next].members|length)==0 then "block" else "profile-loop-"+($n|tostring) end)}
          else {} end)+
         (if $groups[$n].fallback!=null then {fallbackTag:($groups[$n].fallback|tag)} else {} end)]
     else . end) |
    (if any($groups[];.kind=="leastPing" or .kind=="leastLoad") then
      .observatory={subjectSelector:([$groups[]|select(.kind=="leastPing" or .kind=="leastLoad")|.members[]|tag]|unique),
        probeUrl:"https://cp.cloudflare.com/generate_204",probeInterval:"60s",enableConcurrency:false}
     else . end) |
    (if any($rules[];.dnsTarget==true) then
       .outbounds+=[{tag:"profile-dns",protocol:"dns",settings:{}}]
     else . end) |
    [range(0;($groups|length)) as $n | $groups[$n].next as $to |
      select($to!=null and ($groups[$to].members|length)>0) |
      {tag:("profile-loop-"+($n|tostring)),target:("profile-"+($to|tostring))}] as $hops |
    .outbounds+=[$hops[]|{tag,protocol:"loopback",settings:{inboundTag:.tag}}] |
    .routing.domainStrategy=$meta.strategy |
    (first(range(0;($groups|length)) as $i | select(($groups[$i].members|length)>0) | $i) // null) as $pool |
    def localTarget:
      if .balancerTag=="auto-proxy" then del(.balancerTag) +
        (if $pool!=null then {balancerTag:("profile-"+($pool|tostring))} else {outboundTag:"proxy-ru01"} end)
      else . end;
    [$rules[]|.slot as $i|.dnsTarget as $dns|del(.slot,.dnsTarget)|with_entries(select(.value!=null))|
       .+{type:"field"}+(if $dns then {outboundTag:"profile-dns"} elif $i < -1 then {balancerTag:("profile-"+((-2-$i)|tostring))} else {outboundTag:($i|tag)} end)] as $provider |
    # Never move the profile's catch-all before the local proxy list.
    (first(range(0;($provider|length)) as $i | $provider[$i] |
        select((.network=="tcp,udp" or .network=="udp,tcp") and
        (del(.type,.network,.outboundTag,.balancerTag,.ruleTag)|length)==0) | $i) // ($provider|length)) as $cut |
    def isBypass: .outboundTag=="block" or .outboundTag=="direct";
    def smartProxy:
      if ($provider[$cut].balancerTag!=null) then del(.outboundTag)+{balancerTag:$provider[$cut].balancerTag}
      elif (($provider[$cut].outboundTag // "")|startswith("proxy-ru")) then del(.balancerTag)+{outboundTag:$provider[$cut].outboundTag}
      else localTarget end;
    .routing.rules = ([.routing.rules[]|select(.inboundTag!=null)] +
      [$hops[]|{type:"field",inboundTag:[.tag],balancerTag:.target}] +
      [$local[:-1][]|select(isBypass)] + $provider[:$cut] +
      [$local[:-1][]|select(isBypass|not)|smartProxy] + $provider[$cut:] +
      (if $cut==($provider|length) and ($meta.manualJSON==true or env.XS_USE_LOCAL_FALLBACK=="1")
       then [$local[-1]|objects|localTarget] else [] end))
  end
end | configureDNS((env.XS_DNS // "{}"|fromjson);($input[0] // {}))
XRAY_PROFILE
    cat > "$SYSTEM/subscription.jq" <<'XRAY_SUB_PARSER'
# Accept only link lists or Xray profiles. Never run a remote config.
def trimtext:
  explode | [foreach .[] as $c (false; . or ($c>32 and $c!=65279); if . then $c else empty end)] |
  reverse | [foreach .[] as $c (false; . or ($c>32); if . then $c else empty end)] | reverse | implode;
def compact: ltrimstr("\uFEFF")|split("\t")|join("")|split("\r")|join("")|split("\n")|join("")|split(" ")|join("")|split("-")|join("+")|split("_")|join("/");
def unpack:
  (ltrimstr("\uFEFF")) |
  (try fromjson catch null) as $parsed |
  if ($parsed|type)=="object" and ($parsed.profiles|type)=="array" then $parsed.profiles
  elif ($parsed|type)=="object" and ($parsed.configs|type)=="array" then $parsed.configs
  elif ($parsed|type)=="object" and ($parsed.data|type)=="array" then $parsed.data
  elif $parsed!=null then $parsed
  else [split("\r")[]|split("\n")[]|select(contains("vless://") or contains("outbounds"))|trimtext|
    if startswith("vless://") then .
    elif startswith("{") then (try fromjson catch empty)
    else empty end] end;
def nameok: type=="string" and length>0 and length<=2048 and (explode|all(.[];.>=32 and .!=127));
def link:
  . as $o | (.settings.vnext // [{address:.settings.address,port:.settings.port,users:[.settings]}]) as $v |
  $v[0] as $n | $n.users[0] as $u | .streamSettings as $s |
  (if $s.security=="tls" then $s.tlsSettings else $s.realitySettings end) as $r |
  ($s.network // $s.method // "tcp") as $net |
  ($s[($net+"Settings")] // {}) as $tr |
  if ($v|length)!=1 or ($n.users|length)!=1 or (["reality","tls"]|index($s.security))==null or
     (["tcp","raw","grpc","ws","httpupgrade","xhttp"]|index($net))==null or
     ($net!="tcp" and $net!="raw" and ($u.flow // "")!="") or
     ($tr.extra // {})!={} or ($tr.downloadSettings!=null) or
     ((($tr.headers // {})|keys)-["Host","host"]|length)>0 or $o.proxySettings!=null or
     ($s.sockopt.dialerProxy // "")!="" or ($s.tcpSettings.header.type // "none")!="none" or
     (($u.flow // "")!="" and $u.flow!="xtls-rprx-vision") or ($u.encryption // "none")!="none" then error("transport") else
  "vless://\($u.id)@\($n.address):\($n.port // 443)?security=\($s.security)&encryption=none&pbk=\($r.publicKey // $r.password // "")&sni=\($r.serverName // $n.address)&fp=\($r.fingerprint // "chrome")&type=\($net)&flow=\($u.flow // "")&sid=\($r.shortId // "")" +
  (if $net=="grpc" then "&serviceName=\(($tr.serviceName // "")|@uri)&authority=\(($tr.authority // "")|@uri)&mode=\(if $tr.multiMode then "multi" else "gun" end)"
   elif $net=="tcp" or $net=="raw" then ""
   else "&path=\(($tr.path // "/")|@uri)&host=\(($tr.host // $tr.headers.Host // $tr.headers.host // "")|@uri)&mode=\(($tr.mode // "")|@uri)" end)
  + "#"+(($o.tag // "VLESS")|@uri) end;
def strategy:
  (. // "AsIs") as $s | ({"asis":"AsIs","ipifnonmatch":"IPIfNonMatch","ipondemand":"IPOnDemand"}[$s|ascii_downcase] // $s);
def arr: if type=="array" then . else [.] end;
def aslist($label):
  if .==null then [] elif type=="array" then .
  elif type=="object" then [.] else error($label) end;
def textlist($label):
  arr | map(select(.!=null and .!="")) |
  if length>0 and all(.[];type=="string") then . else error($label) end;
def normalize:
  if type!="object" then error("rule") else . end |
  select(.enabled!=false and .disabled!=true) |
  del(.domainMatcher,.ruleTag,.remarks,.remark,.comment,.description,.name,.priorityLabel) |
  (if .enabled==true then del(.enabled) else . end) |
  (if .disabled==false then del(.disabled) else . end) |
  if .attrs=={} then del(.attrs) else . end |
  with_entries(select(.value!=null and .value!=[] and .value!="")) |
  if has("sourceIP") and (has("source")|not) then .source=.sourceIP|del(.sourceIP) else . end |
  if has("localIP") then .localIP|=textlist("localIP") else . end |
  if has("localPort") then .localPort|=(arr|map(tostring)|join(",")|split(" ")|join("")) else . end |
  if has("domains") and (has("domain")|not) then .domain=.domains|del(.domains) else . end |
  if has("domain") then .domain|=textlist("domain") else . end |
  if has("ip") then .ip|=textlist("ip") else . end |
  if has("source") then .source|=textlist("source") else . end |
  if has("protocol") then .protocol|=textlist("protocol") else . end |
  if .type=="Field" then .type="field" else . end |
  if has("network") then .network|=(textlist("network")|join(",")|ascii_downcase|split(" ")|join("")) else . end |
  if has("sourcePort") then .sourcePort|=(arr|map(tostring)|join(",")|split(" ")|join("")) else . end |
  if has("port") then .port|=(arr|map(tostring)|join(",")|split(" ")|join("")) else . end;
def duration:
  type=="string" and length>0 and length<=32 and
  (explode|all(.[];(.>=48 and .<=57) or .==46 or .==104 or .==109 or .==115 or .==117 or .==110));
def validLoad:
  type=="object" and (keys-["expected","maxRTT","tolerance","baselines","costs"]|length)==0 and
  (.expected==null or (.expected|type=="number" and .==floor and .>=0 and .<=65535)) and
  (.maxRTT==null or (.maxRTT|duration)) and
  (.tolerance==null or (.tolerance|type=="number" and .>=0 and .<=1)) and
  (.baselines==null or (.baselines|type=="array" and length<=64 and all(.[];duration))) and
  (.costs==null or (.costs|type=="array" and length<=64 and all(.[];
    type=="object" and (keys-["regexp","match","value"]|length)==0 and .regexp==false and
    (.match|type=="string" and startswith("proxy-ru") and length==10 and (.[8:]|explode|all(.[];.>=48 and .<=57))) and
    (.value|type=="number" and .>=0))));
def safeChain($gs):
  def walkNext($seen):
    . as $n | if .==null then true
    elif type!="number" or .!=floor or .<0 or .>=($gs|length) or ($seen|index($n))!=null then false
    else $gs[$n].next|walkNext($seen+[$n]) end;
  ($gs|length)<=64 and all(range(0;($gs|length));walkNext([]));
# Convert literal tag costs to local outbound names before discarding provider labels.
def loadSettings($tags):
  if .==null then {} elif type!="object" then error("balancer") else . end |
  with_entries(select(.value!=null)) |
  if .costs==[] then del(.costs)
  elif has("costs") then
    .costs as $costs |
    if ($costs|type)!="array" or any($costs[];.regexp==true or (.match|type)!="string") then error("balancer") else
      .costs=[range(0;($tags|length)) as $i |
        first($costs[]|. as $c|select(($tags[$i] // "")|contains($c.match))) |
        {regexp:false,match:("proxy-ru"+(("0"+(($i+1)|tostring))[-2:])),value:.value}]
    end
  else . end;
def profile:
  if type=="string" then
    select(startswith("vless://")) |
    (split("#")|.[1:]|join("#")) as $fragment |
    {name:(if ($fragment|nameok) then $fragment else (split("@")|last|split("?")[0]) end),links:[.],rules:[],complex:false,encoded:true}
  elif type=="object" and (.outbounds|type=="array") then
    if any(.outbounds[];type!="object") then error("outbounds") else . end |
    if .routing!=null and (.routing|type)!="object" then error("routing") else . end |
    if (.routing.domainStrategy // "AsIs"|type)!="string" then error("strategy") else . end |
    . as $cfg | [.outbounds[]|select(.protocol=="vless")] as $nodes |
    [$nodes[] | try link catch empty] as $supported |
    (($nodes|length)-($supported|length)) as $skipped |
    ($nodes|map(.tag)) as $tags |
    [.outbounds[]|select(.protocol=="blackhole")|.tag] as $deny |
    [.outbounds[]|select(.protocol=="freedom")|.tag] as $direct |
    [.outbounds[]|select(.protocol=="dns" and ((.settings // {})|del(.userLevel))=={} and .proxySettings==null)|.tag|strings] as $dnsTags |
    [($cfg.routing.balancers|aslist("balancer"))[]|.tag] as $bn |
    [.outbounds[]|select(.protocol=="loopback" and (.settings.inboundTag|nameok) and (.tag|nameok)) |
        . as $loop |
        [($cfg.routing.rules|aslist("rule"))[] | select(.disabled!=true and .enabled!=false and
          ((.inboundTag|arr|index($loop.settings.inboundTag))!=null))] as $routes |
        {tag:.tag,input:.settings.inboundTag,target:(
          if ($routes|length)==1 and ($routes[0]|keys-["type","inboundTag","balancerTag","ruleTag","network"]|length)==0 and
             ($routes[0].network==null or $routes[0].network=="tcp,udp") and ($routes[0].balancerTag|type)=="string"
          then ($bn|index($routes[0].balancerTag)) else null end)}] as $loops |
    [($cfg.routing.balancers|aslist("balancer"))[] |
       if type!="object" then error("balancer") else . end |
       if (.strategy|type)=="string" then .strategy={type:.strategy} else . end |
       if (.strategy // {}|type)!="object" then error("balancer") else . end |
       .selector|=(if .==[] or .==[""] then . else textlist("balancer") end) | . as $b |
       (.strategy.settings|loadSettings($tags)) as $settings |
       ([$loops[]|select(.tag==$b.fallbackTag)]|first) as $loop |
       {name:.tag,kind:(.strategy.type // "random"),
        members:[range(0;($tags|length)) as $n |
          select(any($b.selector[]?; . as $prefix | ($tags[$n] // "") | startswith($prefix))) | $n+1],
        settings:(if $settings!={} then $settings else null end),next:$loop.target,
        fallback:(if (.fallbackTag // "")=="" or $loop.target!=null then null
          elif ($tags|index($b.fallbackTag))!=null then ($tags|index($b.fallbackTag))+1
          elif ($direct|index($b.fallbackTag))!=null then -1
          elif ($deny|index($b.fallbackTag))!=null then 0 else "unknown" end),
        unsupported:(($settings!={} and (.strategy.type!="leastLoad" or ($settings|validLoad|not))) or
          ($loop!=null and $loop.target==null))} ] as $rawGroups |
    ($rawGroups|map(
      if .kind=="leastLoad" and (.fallback=="unknown" or (.members|length)==0) and (.unsupported|not)
      then .fallback=0 | .guard=true | del(.next) else . end)) as $groups |
    (safeChain($groups) and (($groups|length)==0 or any($groups[];(.members|length)>0))) as $acyclic |
    ($groups|map(.name)) as $names |
    # Resolve client input labels without opening remote listeners. DNS and API
    # producers are local to the original client and must never match all LAN.
    [($cfg.inbounds|aslist("inbounds"))[] | objects | select(
        .protocol=="socks" or .protocol=="http" or .protocol=="tun" or .protocol=="mixed" or
        .protocol=="dokodemo-door" or .protocol=="tunnel") | .tag | strings] as $lan |
    ([$loops[].input,($cfg.api|objects|.tag), ($cfg.metrics|objects|.tag), ($cfg.dns|objects|.tag),
       ($cfg.dns|objects|.servers[]? | objects | .tag)] |
       map(strings) | unique) as $services |
    ([$cfg.dns|objects|(.tag,.servers[]?.tag?)|strings]|unique) as $dnsInputs |
    def service:
      . as $t | (($services|index($t))!=null or
        (($lan|index($t))==null and (ascii_downcase as $lower |
          (["api","api-in","metrics","metrics-in","dns","dns-in","dns-internal","dns-local","dns-remote","dns-direct","dns-proxy","dns-query","dns-out","dns-inbound","dns-server","dns-tag","dnsin","dnsout"]|index($lower))!=null)));
    [($cfg.routing.rules|aslist("rule")) | to_entries[] | .key as $pos |
      (.value | try normalize catch error("rule#"+(($pos+1)|tostring)+"#"+.)) |
      if has("inboundTag") then
        (.inboundTag|arr) as $raw |
        if ($raw|length)>64 or any($raw[];(nameok|not) or length>128) then
          error("rule#"+(($pos+1)|tostring)+"#inboundTag")
        else
          (.inboundTag=($raw|map(select(service|not))|unique),
           .inboundTag=($raw|map(. as $t|select(($dnsInputs|index($t))!=null))|unique)) |
          if (.inboundTag|length)==0 then empty
          elif (keys-["type","outboundTag","balancerTag","inboundTag"]|length)==0 then .network="tcp,udp"
          else . end
        end
      else . end | . as $r |
      ($tags|index($r.outboundTag)) as $idx |
      ($names|index($r.balancerTag)) as $group |
      def reject($why): {problem:("№"+(($pos+1)|tostring)+" · "+$why)};
      ($r|keys-["type","inboundTag","domain","ip","port","network","protocol","source","sourcePort","localIP","localPort","attrs","outboundTag","balancerTag"]) as $extra |
      if ($extra|length)>0 then
        (["inboundTag","process","processName","user","packageName","app","vlessRoute","route","action","outbound","ruleSet","domainSuffix","sourceGeoIP","enabled","disabled","sourceIP","domains","ipCidr","portRange","invert","and","or","not","tcp","udp","balancer","protocols","tag","id","index"] |
          map(. as $key | select(($extra|index($key))!=null))) as $known |
        reject(if ($known|length)>0 then "условие "+($known|join(", ")) else "неизвестное поле правила" end)
      elif ($r.type // "field")!="field" then reject("тип правила отличается от field")
      elif ($r.outboundTag!=null and $r.balancerTag!=null) then reject("одновременно заданы outboundTag и balancerTag")
      elif ($r|keys-["type","outboundTag","balancerTag"]|length)==0 then reject("нет условий маршрутизации")
      elif $r.balancerTag!=null then
        if ($r.balancerTag|type)!="string" or $group==null then reject("balancerTag не найден в balancers")
        elif ($groups[$group].members|length)==0 then del(.type,.balancerTag)+{slot:0}
        else del(.type,.balancerTag)+{slot:(-2-$group)} end
      elif ($r.outboundTag|type)!="string" then reject("нет outboundTag или balancerTag")
      elif $idx!=null then del(.type,.outboundTag)+{slot:($idx+1)}
      elif ($deny|index($r.outboundTag))!=null then del(.type,.outboundTag)+{slot:0}
      elif ($direct|index($r.outboundTag))!=null then del(.type,.outboundTag)+{slot:-1}
      elif ($dnsTags|index($r.outboundTag))!=null then del(.type,.outboundTag)+{slot:0,dnsTarget:true}
      else ([$cfg.outbounds[]|select(.tag==$r.outboundTag)|.protocol]|first) as $proto |
        reject(if $proto==null then "outboundTag не найден в outbounds"
          elif $proto=="dns" then "особые настройки DNS-выхода"
          elif (["socks","http","shadowsocks","trojan","vmess","wireguard","loopback","hysteria"]|index($proto))!=null then "тип выхода "+$proto
          else "неподдерживаемый тип выхода" end)
      end] as $parsedRules |
    [$parsedRules[]|.problem|strings] as $problems |
    def dnsInput: (.inboundTag[0] // null) as $t | ($dnsInputs|index($t))!=null;
    [$parsedRules[]|select(.problem==null and (dnsInput|not))] as $rules |
    [$parsedRules[]|select(.problem==null and dnsInput)] as $dnsRules |
    ([$rules[].inboundTag[]?]|unique) as $routesIn |
    ([$rules[]|.inboundTag|arrays]|unique|length>1) as $different |
    if ($routesIn|length)>64 then error("inbounds") else . end |
    {name:([.remarks,.remark,.name,.ps,.title,$nodes[0].tag,"Xray"]|map(select(nameok))|first),
     links:$supported,skipped:$skipped,
     entries:(if $different then $routesIn else [] end),
     issue:(if ($supported|length)==0 then "Нет совместимых VLESS с TLS или Reality"
            elif ($supported|length)>64 then "Более 64 узлов" else null end),
     guarded:any($groups[];.guard==true),directReserve:any($groups[];.fallback == -1),
     groups:[$groups[]|{kind,members,fallback,settings,next}|with_entries(select(.value!=null))],
     defaultSlot:(if .outbounds[0].protocol=="freedom" then -1 elif .outbounds[0].protocol=="blackhole" then 0 else 1 end),
     strategy:(.routing.domainStrategy|strategy),
     rules:$rules,encoded:false,
     resolver:($cfg.dns|if type=="object" and (.servers|type)=="array" and (.servers|length)>0 then
       {servers:[.servers[]|if type=="object" then
         {address,port,domains,expectIPs,unexpectedIPs,skipFallback,queryStrategy,disableCache,tag}|with_entries(select(.value!=null))
         else . end],tag,hosts,queryStrategy,disableCache,disableFallback,disableFallbackIfMatch,rules:$dnsRules}|with_entries(select(.value!=null))
       else null end),
     complex:($skipped>0 or (["AsIs","IPIfNonMatch","IPOnDemand"]|index($cfg.routing.domainStrategy|strategy))==null or
       ([.outbounds[].tag|strings] | length!=(unique|length)) or any($rules[]?; .!=null and any(.domain[]?,.ip[]?;ascii_downcase|startswith("ext:") or startswith("ext-ip:") or startswith("ext-domain:"))) or ($problems|length)>0 or ($names|length!=(unique|length)) or
       ($acyclic|not) or any($groups[];.unsupported or .fallback=="unknown" or (.name|type)!="string" or ((.members|length)==0 and .guard!=true) or (.kind!="roundRobin" and .kind!="random" and .kind!="leastPing" and .kind!="leastLoad")) or .routing.script!=null or
       (["vless","blackhole","freedom"]|index($cfg.outbounds[0].protocol))==null)}
    | if .complex then .reason=(
        if $skipped>0 then "Есть несовместимые транспорты VLESS"
        elif $cfg.routing.script!=null then "Сценарий маршрутизации"
        elif ($problems|length)>0 then "Правила "+($problems[:3]|join(" / "))+(if ($problems|length)>3 then " и ещё "+((($problems|length)-3)|tostring) else "" end)
        elif ($acyclic|not) or any($groups[];.unsupported or .fallback=="unknown" or ((.members|length)==0 and .guard!=true) or (.kind!="roundRobin" and .kind!="random" and .kind!="leastPing" and .kind!="leastLoad")) then "Параметры балансировщика"
        elif any($rules[];any(.domain[]?,.ip[]?;ascii_downcase|startswith("ext"))) then "Внешний файл правил"
        else "Проверь теги выходов и стратегию маршрутизации" end) else . end
  else empty end;
. as $raw | unpack | if .==[] then ($raw|compact|@base64d|unpack) else . end |
(if type=="array" then . else [.] end) |
# Only emit local labels. Raw jq errors can include the subscription contents.
def problem:
  def field:
    ({"domain":"domain","ip":"ip","network":"network","protocol":"protocol","source":"source","localIP":"localIP","inboundTag":"inboundTag"}[.] // "структура");
  if type!="string" then "Структура профиля"
  elif startswith("rule#") then
    split("#") as $parts |
    if ($parts[1]|length>0 and length<=6 and (explode|all(.[];.>=48 and .<=57)))
    then "Правило №"+$parts[1]+" · "+($parts[2]|field) else "Проверь routing.rules" end
  else ({"rule":"Проверь routing.rules","routing":"Проверь раздел routing",
         "strategy":"Проверь routing.domainStrategy","balancer":"Проверь routing.balancers",
         "outbounds":"Проверь список outbounds","inbounds":"Проверь список inbounds"}[.] //
        "Не удалось разобрать связи между правилами и выходами") end;
def unavailable($reason):
  [.outbounds[]? | objects | select(.protocol=="vless")] as $nodes |
  [$nodes[] | try link catch empty] as $valid |
  {name:([.remarks,.remark,.name,.ps,.title,$nodes[0].tag,"Xray"]|map(select(nameok))|first),
   links:$valid,rules:[],complex:true,encoded:false,reason:$reason,
   skipped:(($nodes|length)-($valid|length)),
   issue:(if ($valid|length)==0 then $reason elif ($valid|length)>64 then "Более 64 узлов" else null end)};
[.[] | . as $entry |
    (try profile catch (
        problem as $reason | $entry | select(type=="object" and has("outbounds")) |
        unavailable($reason)
    )) |
    select(.name|nameok) |
    if all(.links[];type=="string" and length<=2048 and (explode|all(.[];.>=32 and .!=127)))
    then . else .links=[] | .issue="Недопустимая ссылка" end] |
select(length>0 and length<=256) |
if length>1 and length<=64 and all(.[];.encoded and .issue==null) then
  [{name:"Все узлы VLESS",links:[.[].links[]],rules:[],complex:false,encoded:false,group:true}] + .
else . end
XRAY_SUB_PARSER
    rm -f "$SYSTEM/inspect.jq" /tmp/xray-smart-sub-report
    cat > "$SYSTEM/subscription.sh" <<'XRAY_SUB'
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
XRAY_SUB
    chmod 700 "$SYSTEM/subscription.sh"
    cat > "$SYSTEM/routing.jq" <<'XRAY_ROUTING_JQ'
# $routes, $nodes, $has_geo, $node_count and $assets are supplied by the renderer.
def target($action):
  if $action == "proxy" then
    if $node_count == 1 then {outboundTag:"proxy-ru01"} else {balancerTag:"auto-proxy"} end
  else {outboundTag:$action} end;
def rules_for($action):
  $routes[0][$action] as $g |
  if $routes[0].mixed!=true and $action == $routes[0].fallback and ($action=="proxy" or $routes[0].skipFallback==true) then []
  else
  ($g.domains + (if $has_geo then [$g.geosite[] | "geosite:" + .] else [] end)) as $domains |
  ($g.ips + (if $has_geo then [$g.geoip[] | "geoip:" + .] else [] end)) as $ips |
  (if ($domains|length)>0 then [{type:"field",domain:$domains} + target($action)] else [] end) +
  (if ($ips|length)>0 then [{type:"field",ip:$ips} + target($action)] else [] end) end;
.outbounds = [.outbounds[] | select(.tag=="direct")] + [{tag:"block",protocol:"blackhole",settings:{}}] + $nodes |
.env.XRAY_LOCATION_ASSET=$assets |
.api={tag:"smart-api",listen:"127.0.0.1:10085",services:["RoutingService"]} |
.inbounds += [range(1;$node_count+1) | {tag:("probe-ru"+tostring),listen:"127.0.0.1",port:(10840+.),protocol:"socks",settings:{auth:"noauth",udp:false}}] |
.routing.domainStrategy="IPOnDemand" |
.routing.rules = ([{type:"field",inboundTag:["bootstrap-dns"],outboundTag:"direct"}] + [range(1;$node_count+1) | {type:"field",inboundTag:[("probe-ru"+tostring)],outboundTag:("proxy-ru"+(("0"+tostring)[-2:]))}] +
  (rules_for("block") + rules_for("direct") + rules_for("proxy") +
  [{type:"field",network:"tcp,udp"} + target($routes[0].fallback // "direct")])) |
if $node_count == 1 then del(.routing.balancers,.observatory)
else .routing.balancers=[{tag:"auto-proxy",selector:["proxy-ru"],strategy:{type:"random"}}] | del(.observatory,.burstObservatory)
end
XRAY_ROUTING_JQ
    mkdir -p /usr/share/rpcd/ucode
    cat > "$SYSTEM/geo-compact.uc" <<'XRAY_GEO_COMPACT'
// Sequential protobuf reader: regular file or FIFO, never stores the full DAT.
import { open, readfile, writefile } from 'fs';
if (length(ARGV) < 4 || length(ARGV) > 6) die('Invalid DAT arguments');
let sizes = {};
let budget = length(ARGV) >= 5 ? int(ARGV[4]) : 120000000;
let source = open(ARGV[0], 'r');
let target = open(ARGV[1], 'w', 0o600);
if (!source || !target) die('Cannot open geodata files');
let wanted = json(readfile(ARGV[2]));
if (type(wanted) != 'array' || length(wanted) > 512) die('Invalid categories');
let names = {}, found = {}, available = [], position = 0, total = 0;
for (let code in wanted) {
    if (type(code) != 'string' || !match(code, /^[A-Z0-9_!-]{1,80}$/)) die('Invalid category');
    names[code] = true;
}
function take(n) {
    let s = source.read(n);
    if (s == null) die('Read error');
    position += length(s);
    if (position > 120000000) die('DAT exceeds size limit');
    if (length(s) != n) die('Truncated protobuf');
    return s;
}
function varint() {
    let value = 0, factor = 1, raw = '';
    for (let i = 0; i < 8; i++) {
        let c = take(1); raw += c;
        let b = ord(c); value += (b % 128) * factor;
        if (b < 128) return {value:value,raw:raw};
        factor *= 128;
    }
    die('Invalid varint');
}
function put(s) {
    total += length(s);
    if (target.write(s) != length(s)) die('No space or write error');
}
while (true) {
    let field = source.read(1);
    if (field == '') break;
    if (field == null || ord(field) != 10) die('Invalid top-level field');
    position++;
    let size = varint();
    let end = position + size.value;
    if (size.value < 3 || end > 120000000 || ord(take(1)) != 10) die('Invalid category entry');
    let n = varint();
    if (n.value < 1 || n.value > 256 || position + n.value > end) die('Invalid category name length');
    let name = uc(take(n.value));
    if (match(name, /^[A-Z0-9_!-]{1,80}$/)) push(available,name);
    let keep = names[name];
    if (length(ARGV) == 6 && (keep || ARGV[1] == '/dev/null') && match(name, /^[A-Z0-9_!-]{1,80}$/))
        sizes[name] = 1 + length(size.raw) + size.value;
    if (keep) {
        if (found[name]) die('Duplicate category: '+name);
        found[name] = true;
        if (total + 1 + length(size.raw) + size.value > budget) die('DAT_BUDGET');
        put(field + size.raw + chr(10) + n.raw + name);
    }
    while (position < end) {
        let remaining = end-position;
        let chunk = take(remaining > 32768 ? 32768 : remaining);
        if (keep) put(chunk);
    }
}
if (!position) die('Empty DAT stream');
for (let code in wanted) if (!found[code]) die('Missing category: '+code);
if (!target.close()) die('Cannot close geodata');
source.close();
if (writefile(ARGV[3], available) == null) die('Cannot save category catalog');
if (length(ARGV) == 6 && writefile(ARGV[5], sizes) == null) die('Cannot save category catalog');
print('Extracted ',length(wanted),' categories, ',total,' bytes\n');
XRAY_GEO_COMPACT
    ucode -c -o /tmp/xray-smart-geo-check.uc "$SYSTEM/geo-compact.uc" ||
        fail 'Парсер баз geosite/geoip не компилируется.'
    rm -f /tmp/xray-smart-geo-check.uc
    cat > "$SYSTEM/geo-update.sh" <<'XRAY_GEO_UPDATE'
#!/bin/sh
set -eu
umask 077
[ ! -d /tmp/xray-smart-manager-update.lock ] || exit 0
[ ! -d /tmp/xray-smart-web-job.lock ] || [ "${XRAY_DAT_BUTTON:-0}" = 1 ] || exit 0

ROOT=/etc/xray-smart
SYSTEM=/usr/libexec/xray-smart
. "$SYSTEM/runtime.sh"
ASSET=$ROOT/geo
SOURCE=https://raw.githubusercontent.com/runetfreedom/russia-v2ray-rules-dat/release
TEMP=''
LOCK=/tmp/xray-smart-update.lock
selected=${1:-$ROOT/routes.json}
if [ "$#" -eq 0 ] && [ -f "$ROOT/pending-routes.json" ]; then selected=$ROOT/pending-routes.json; fi
log() { echo "$(date '+%F %T') geo: $*" >> "$ROOT/manager.log"; }
phase='Подготовка'
detail=''
check_pid=
monitor_pid=
progress() {
    phase=$1
    printf '%s\n' "$phase" > /tmp/xray-smart-dat-phase || true
}
problem() {
    detail=$*
    log "$phase — $*"
    if [ "${XRAY_DAT_BUTTON:-0}" = 1 ]; then printf '%s — %s\n' "$phase" "$*" > /tmp/xray-smart-geo-message; fi
    exit 1
}
free_kib() { df -Pk "$1" | awk 'END {print $4+0}'; }
dat_budget() {
    awk -v tmp="$(free_kib /tmp)" -v flash="$(free_kib "$ASSET")" \
        -v ram="$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)" 'BEGIN {
        n=(tmp-4096)*1024
        if (ram>0 && (ram-16384)*1024<n) n=(ram-16384)*1024
        if ((flash-4096)*1024<n) n=(flash-4096)*1024
        if (n<0) n=0
        if (n>120000000) n=120000000
        printf "%.0f",n
    }'
}
download_pid=
stage=$ASSET/.incoming
installed=no
committed=no
cleanup() {
    result=$?
    if [ -n "$check_pid" ]; then kill "$check_pid" 2>/dev/null || true; wait "$check_pid" 2>/dev/null || true; fi
    if [ -n "$monitor_pid" ]; then kill "$monitor_pid" 2>/dev/null || true; wait "$monitor_pid" 2>/dev/null || true; fi
    if [ -n "$download_pid" ]; then kill "$download_pid" 2>/dev/null || true; wait "$download_pid" 2>/dev/null || true; fi
    trap - EXIT HUP INT TERM
    set +e
    if [ "$installed" = yes ] && [ "$committed" != yes ]; then
        if smart_geo_recover;then
            [ "$live" != yes ] || XS_RELOAD=1 /etc/init.d/xray-smart restart >/dev/null 2>&1 || true
            log 'Сбой установки DAT. Предыдущие базы и конфигурация возвращены.'
        else log 'Откат не завершён. Проверь место и запусти диагностику.';fi
    fi
    if [ "$result" != 0 ]; then
        progress "Ошибка · $phase — ${detail:-проверь журнал управления.}"
    else
        progress ''
    fi
    if [ -d "$stage" ] && [ ! -L "$stage" ]; then
        rm -f "$stage/geosite.dat" "$stage/geoip.dat"
        if [ "$committed" = yes ]; then rm -f "$stage/geosite.old" "$stage/geoip.old"; fi
        rm -rf "$stage/preparing" "$stage/discard"
        rmdir "$stage" 2>/dev/null || true
    fi
    rm -f "$ASSET/geosite.dat.new" "$ASSET/geoip.dat.new" "$ROOT/routes.json.new"
    rm -rf "$TEMP"
    rm -f "$LOCK/owner.$$"; rmdir "$LOCK" 2>/dev/null || true
    exit "$result"
}
[ ! -d /tmp/xray-smart-core.lock ] || { log 'Дождись обновления ядра.'; exit 1; }
[ -d /tmp/xray-smart-restore.lock ] && [ "$#" -eq 0 ] && { log 'Выполняется восстановление бэкапа.'; exit 1; }
mkdir "$LOCK" 2>/dev/null || { log 'Обновление уже идёт.'; exit 1; }
touch "$LOCK/owner.$$" || { rmdir "$LOCK"; exit 1; }
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
progress 'Подготовка'
TEMP=$(mktemp -d /tmp/xray-smart-update.XXXXXX)
mkdir -p "$ASSET"
[ ! -L "$stage" ] || problem 'Проверь каталог подготовки DAT.'
mkdir -p "$stage"
[ ! -d "$stage/recovery" ] || problem 'Нужно восстановление DAT. Перезапусти службу.'
if [ -d "$stage/discard" ];then rm -f "$stage/geosite.old" "$stage/geoip.old";fi
rm -rf "$stage/preparing" "$stage/discard"
[ ! -e "$stage/geosite.old" ] && [ ! -e "$stage/geoip.old" ] || problem 'Остались данные прерванной замены DAT. Требуется проверка.'
rm -f "$stage/geosite.dat" "$stage/geoip.dat"
rm -f "$ASSET/geosite.dat.new" "$ASSET/geoip.dat.new"
ucode "$SYSTEM/routes.uc" normalize "$selected" "$TEMP/routes.json"
mixed=''
for prof in "$ROOT/profile.json" "${XRAY_DAT_PROFILE:-/dev/null}/rules"; do
    if [ -s "$prof" ] && jq -e 'type=="array" and length>0' "$prof" >/dev/null;then mixed=mixed;fi
done
ucode "$SYSTEM/routes.uc" categories "$TEMP/routes.json" "$TEMP/categories.json" "$mixed"
# Retain categories used by the running and parked profiles across nightly updates.
(
    set -- /dev/null
    for f in "$ROOT/profile.json" "$ROOT/saved-subscription.json" "${XRAY_DAT_PROFILE:-/dev/null}/rules" "${XRAY_DAT_PROFILE:-/dev/null}/saved-rules";do
        [ ! -s "$f" ] || set -- "$@" "$f"
    done
    smart_profile_categories "$@"
) > "$TEMP/profile-categories" || problem 'Не удалось прочитать категории подписки.'
# Keep the old selection usable if the import later rolls back.
if [ -n "${XRAY_DAT_PROFILE:-}" ] && [ -d /tmp/xray-smart-restore.lock ] && [ -s "$ROOT/categories.json" ];then
    jq -c --slurpfile old "$ROOT/categories.json" '
        .geosite += ($old[0].geosite // []) | .geoip += ($old[0].geoip // [])' "$TEMP/profile-categories" > "$TEMP/combined"
    mv "$TEMP/combined" "$TEMP/profile-categories"
fi
live=no
smart_running && live=yes
if [ "$live" = no ] && [ -f "$ROOT/enabled" ] && [ "${XRAY_DAT_CHECK:-0}" != 1 ];then problem 'Служба включена, но не отвечает.';fi
rm -f /tmp/xray-smart-dat-offer /tmp/xray-smart-dat-check
changed=no
ports=$(smart_ports)
[ -n "$ports" ] || { log 'Нет VLESS-ключей.'; exit 1; }
# Only compact output is written to /tmp. Full DAT goes through a bounded FIFO.
for kind in geosite geoip; do
    jq -c --arg k "$kind" --slurpfile p "$TEMP/profile-categories" '[(.[$k][],$p[0][$k][])|ascii_upcase]|unique' "$TEMP/categories.json" > "$TEMP/$kind-requested.json"
    progress "Загрузка и обработка $kind.dat"
    budget=$(dat_budget)
    downloaded=no
    for port in $ports; do
        rm -f "$TEMP/stream"
        mkfifo "$TEMP/stream"
        # Open the FIFO before curl connects, so connection failures also deliver EOF.
        (smart_get "$port" \
            --connect-timeout 8 --max-time 240 --max-filesize 120000000 \
            "$SOURCE/$kind.dat") > "$TEMP/stream" 2> "$TEMP/curl.log" &
        download_pid=$!
        parsed=no
        if ucode "$SYSTEM/geo-compact.uc" "$TEMP/stream" "$TEMP/$kind.dat" \
            "$TEMP/$kind-requested.json" "$TEMP/$kind-catalog.json" "$budget" "$TEMP/$kind-new.json" > "$TEMP/parse.log" 2>&1; then
            parsed=yes
        else
            grep -q "Missing category:" "$TEMP/parse.log" || kill "$download_pid" 2>/dev/null || true
        fi
        fetched=no
        if wait "$download_pid"; then fetched=yes; fi
        download_pid=
        rm -f "$TEMP/stream"
        if [ "$parsed" = yes ] && [ "$fetched" = yes ]; then downloaded=yes; break; fi
        if grep -Eq 'DAT_BUDGET|No space or write error|Cannot close geodata|Cannot save category catalog|Cannot open geodata' "$TEMP/parse.log"; then
            problem "Не удалось записать $kind.dat. Доступно для базы $((budget/1024)) КиБ. Проверь место и сократи выбор категорий. Рабочие базы сохранены."
        fi
        if [ "$fetched" = yes ]; then
            missing=$(sed -n 's/.*Missing category: \([A-Z0-9_!-]*\).*/\1/p' "$TEMP/parse.log" | head -1)
            [ -z "$missing" ] || problem "В $kind.dat отсутствует категория $missing. Проверь маршрутизацию. Рабочие базы сохранены."
            tail -12 "$TEMP/parse.log" >> "$ROOT/manager.log"
        else
            tail -12 "$TEMP/curl.log" >> "$ROOT/manager.log"
        fi
        rm -f "$TEMP/$kind.dat"
    done
    [ "$downloaded" = yes ] || problem "Не удалось загрузить или прочитать $kind.dat. Рабочие базы сохранены."
    # Reuse the same streaming parser for the current compact file. Never publish raw records.
    echo '[]' > "$TEMP/empty.json"
    if [ ! -s "$ASSET/$kind.dat" ]; then
        echo '{}' > "$TEMP/$kind-old.json"
    elif ! ucode "$SYSTEM/geo-compact.uc" "$ASSET/$kind.dat" /dev/null "$TEMP/empty.json" "$TEMP/ignored.json" 120000000 "$TEMP/$kind-old.json" >/dev/null 2>&1; then
        echo 'null' > "$TEMP/$kind-old.json"
    fi
    if ! cmp -s "$TEMP/$kind.dat" "$ASSET/$kind.dat"; then changed=yes; fi
    if [ "${XRAY_DAT_CHECK:-0}" = 1 ];then rm -f "$TEMP/$kind.dat";continue;fi
    if cmp -s "$TEMP/$kind.dat" "$ASSET/$kind.dat"; then
        ln -s "$ASSET/$kind.dat" "$stage/$kind.dat"
    else
        cp "$TEMP/$kind.dat" "$stage/$kind.dat" || problem "Не удалось записать $kind.dat. Проверь место."
        cmp -s "$TEMP/$kind.dat" "$stage/$kind.dat" || problem "Ошибка записи $kind.dat."
    fi
    rm -f "$TEMP/$kind.dat"
done
progress 'Сравнение категорий DAT'
jq -cn --arg stamp "$(date -Iseconds)" --slurpfile routes "$TEMP/routes.json" \
    --slurpfile so "$TEMP/geosite-old.json" --slurpfile sn "$TEMP/geosite-new.json" \
    --slurpfile io "$TEMP/geoip-old.json" --slurpfile inn "$TEMP/geoip-new.json" '
    def group($kind;$old;$new):
        $routes[0] as $r |
        {old:($old|if .==null then null else [.[]] end),new:[$new[]],
         covered:(if $r.fallback=="proxy" or $r.skipFallback==true then (($r[$r.fallback][$kind] // [])|length) else 0 end)};
    {stamp:$stamp,geosite:group("geosite";$so[0];$sn[0]),geoip:group("geoip";$io[0];$inn[0])}' > "$TEMP/comparison" &&
    mv "$TEMP/comparison" /tmp/xray-smart-dat-comparison || log 'Не удалось сохранить сравнение DAT.'
if [ "$changed" = no ] && [ ! -f "$ROOT/pending-routes.json" ]; then
    for kind in geosite geoip;do
        cmp -s "$TEMP/$kind-catalog.json" "$ROOT/$kind-catalog.json" || cp "$TEMP/$kind-catalog.json" "$ROOT/$kind-catalog.json"
    done
    echo current > /tmp/xray-smart-dat-check
    date -Iseconds > "$ROOT/last-geo-check"
    exit 0
fi
touch /tmp/xray-smart-dat-offer
date -Iseconds > "$ROOT/last-geo-check"
echo available > /tmp/xray-smart-dat-check
[ "${XRAY_DAT_CHECK:-0}" != 1 ] || exit 0
progress 'Сборка конфигурации'
rm -f "$TEMP/"*-requested.json "$TEMP/parse.log" "$TEMP/curl.log"
if [ -n "${XRAY_DAT_PROFILE:-}" ];then
    XRAY_PROFILE_FILE="$XRAY_DAT_PROFILE/rules" sh "$SYSTEM/installer.sh" candidate "$XRAY_DAT_PROFILE/links" "$TEMP/routes.json" "$stage/" "$TEMP/config.json" || problem 'Не удалось проверить маршруты подписки.'
else
    sh "$SYSTEM/installer.sh" candidate "$ROOT/links.txt" "$TEMP/routes.json" "$stage/" "$TEMP/config.json" || problem 'Не удалось собрать конфигурацию.'
fi
# Sample the validator only. VmHWM may be unavailable for a short-lived process.
sample_peak() {
    peak=0
    while [ -r "/proc/$1/status" ]; do
        while read -r field value rest; do
            if [ "$field" = VmHWM: ]; then
                if [ "$value" -gt "$peak" ]; then
                    peak=$value
                    echo "$peak" > "$TEMP/peak"
                fi
                break
            fi
        done 2>/dev/null < "/proc/$1/status" || break
        sleep 1
    done
}
metrics=''
for attempt in 1 2; do
    available=$(awk '/^MemAvailable:/ {print int($2/1024)}' /proc/meminfo)
    case "$available" in ''|*[!0-9]*) problem 'Не удалось определить доступную ОЗУ.';; esac
    if [ "$attempt" = 1 ]; then
        label='Проверка Xray'
        gc=30
        limit=$((available*65/100))
    else
        label='Экономная проверка Xray'
        gc=12
        limit=$((available*45/100))
        [ "$limit" -lt "$previous" ] || limit=$((previous*7/10))
    fi
    progress "$label · доступно $available МиБ"
    [ "$available" -ge 48 ] || problem 'Мало свободной ОЗУ для проверки. Прежние DAT сохранены.'
    previous=$limit
    rm -f "$TEMP/peak"
    rc=0
    GOMEMLIMIT="${limit}MiB" GOGC="$gc" GOMAXPROCS=1 XRAY_LOCATION_ASSET="$stage" /usr/bin/xray run -test -c "$TEMP/config.json" > "$TEMP/test.log" 2>&1 &
    check_pid=$!
    sample_peak "$check_pid" &
    monitor_pid=$!
    wait "$check_pid" || rc=$?
    check_pid=
    wait "$monitor_pid" || true
    monitor_pid=
    peak=$(cat "$TEMP/peak" 2>/dev/null || true)
    peak_kib=${peak:-0}
    if [ -n "$peak" ]; then peak="$peak КиБ"; else peak='нет замера'; fi
    summary="№$attempt · доступно $available МиБ · GOMEMLIMIT $limit МиБ · пик RSS $peak · код $rc"
    metrics="${metrics:+$metrics / }$summary"
    printf '%s\n' "$metrics" > /tmp/xray-smart-dat-memory || true
    [ "$rc" != 0 ] || break
    tail -12 "$TEMP/test.log" >> "$ROOT/manager.log"
    if [ "$rc" = 137 ] || grep -Eiq 'out of memory|cannot allocate memory|Killed' "$TEMP/test.log"; then
        if [ "$attempt" = 1 ]; then
            if [ "$peak_kib" -ge "$((available*1024))" ]; then
                problem "Пик Xray $((peak_kib/1024)) МиБ достиг доступной ОЗУ. Повтор пропущен. Прежние DAT сохранены. Подробности в диагностике."
            fi
            progress 'Возможна нехватка ОЗУ · подготовка экономной проверки'
            sleep 2
            continue
        fi
        problem 'Обе проверки прерваны. Возможна нехватка ОЗУ. Прежние DAT сохранены.'
    fi
    problem 'Xray отклонил конфигурацию с новыми DAT. Прежние базы сохранены.'
done
progress 'Установка проверенных DAT'
jq -c --arg path "$ASSET/" '.env.XRAY_LOCATION_ASSET=$path' "$TEMP/config.json" > "$TEMP/ready.json"
mkdir "$stage/preparing"
for item in config.json routes.json categories.json geosite-catalog.json geoip-catalog.json pending-routes.json; do
    [ ! -f "$ROOT/$item" ] || cp -p "$ROOT/$item" "$stage/preparing/$item"
done
for kind in geosite geoip;do
    [ -e "$ASSET/$kind.dat" ] || touch "$stage/preparing/$kind.absent"
done
mv "$stage/preparing" "$stage/recovery"
sync
commit_geo(){
    sync
    mv "$stage/recovery" "$stage/discard"
    committed=yes
}
installed=yes
for kind in geosite geoip; do
    [ ! -L "$stage/$kind.dat" ] || continue
    if [ -f "$ASSET/$kind.dat" ]; then mv "$ASSET/$kind.dat" "$stage/$kind.old"; fi
    mv "$stage/$kind.dat" "$ASSET/$kind.dat"
done
if [ -n "${XRAY_DAT_PROFILE:-}" ];then
    # Activation will independently validate and atomically replace the running config.
    for kind in geosite geoip;do cp "$TEMP/$kind-catalog.json" "$ROOT/$kind-catalog.json";done
    commit_geo
    rm -f /tmp/xray-smart-dat-offer
    echo current > /tmp/xray-smart-dat-check
    date -Iseconds > "$ROOT/last-geo-update"
    exit 0
fi
mv -f "$TEMP/ready.json" /etc/xray-smart/config.json
if [ "$live" = yes ];then
    progress 'Перезапуск Xray'
    XS_RELOAD=1 /etc/init.d/xray-smart restart
    smart_wait && sleep 1 && smart_running || problem 'Xray не запустился с новыми DAT. Запущен откат.'
fi
progress 'Сохранение маршрутов'
# Selection and DAT are committed together after the running config is valid.
cp "$TEMP/routes.json" "$ROOT/routes.json.new"
mv -f "$ROOT/routes.json.new" "$ROOT/routes.json"
cp "$TEMP/categories.json" "$ROOT/categories.json"
for kind in geosite geoip; do cp "$TEMP/$kind-catalog.json" "$ROOT/$kind-catalog.json"; done
rm -f "$ROOT/pending-routes.json"
commit_geo
rm -f /tmp/xray-smart-dat-offer
echo current > /tmp/xray-smart-dat-check
date -Iseconds > "$ROOT/last-geo-update"
if [ "$live" = yes ] && [ ! -d /tmp/xray-smart-restore.lock ]; then
    XRAY_GEO_COMMITTED=1 sh "$SYSTEM/installer.sh" check-nodes || log 'Проверка после DAT отложена или не завершена. Повтор в фоне.'
fi
XRAY_GEO_UPDATE
    cat > "$SYSTEM/github-update.sh" <<'XRAY_GITHUB'
#!/bin/sh
set -eu
umask 077
ROOT=/etc/xray-smart
SYSTEM=/usr/libexec/xray-smart
. "$SYSTEM/runtime.sh"
mode=${1:-}
pin=${2:-}
if [ "$0" = "$SYSTEM/github-update.sh" ]; then
    runner=$(mktemp /tmp/xray-smart-runner.XXXXXX)
    trap 'rm -f "$runner"' EXIT
    trap 'exit 1' INT TERM HUP
    cp "$0" "$runner"
    rc=0
    sh "$runner" "$mode" "$pin" || rc=$?
    exit "$rc"
fi
base=https://raw.githubusercontent.com/mynameisvyach/Xray-Smart/main
status=/tmp/xray-smart-github.json
lock=/tmp/xray-smart-manager-update.lock
offer=$ROOT/github-offer.json
case "$mode" in
    daily|manual) ;;
    install) [ -d /tmp/xray-smart-web-job.lock ] || exit 2 ;;
    *) exit 2 ;;
esac
if [ "$mode" = daily ]; then
    for attempt in 1 2 3 4 5; do
        if [ ! -d /tmp/xray-smart-web-job.lock ] && [ ! -d /tmp/xray-smart-update.lock ] && [ ! -d /tmp/xray-smart-core.lock ] && [ ! -d /tmp/xray-smart-restore.lock ]; then break; fi
        sleep 60
    done
    [ ! -d /tmp/xray-smart-web-job.lock ] || exit 0
fi
for other in update restore core; do [ ! -d "/tmp/xray-smart-$other.lock" ] || exit 1; done
mkdir "$lock" 2>/dev/null || exit 1
touch "$lock/owner.$$" || { rmdir "$lock"; exit 1; }
work=''
trap 'rm -rf "$work";rm -f "$lock/owner.$$"; rmdir "$lock" 2>/dev/null || true' EXIT
trap 'exit 1' INT TERM HUP
work=$(mktemp -d /tmp/xray-smart-github.XXXXXX)
digest=''
version=''
report(){
    printf '%s\n' "$2"
    jq -n --argjson sequence "${sequence:-0}" --argjson available "$1" --arg digest "$digest" --arg version "$version" --arg message "$2" --arg checked "$(date -Iseconds)" \
        '{sequence:$sequence,available:$available,digest:$digest,version:$version,message:$message,checked:$checked}' > "$work/status"
    if [ "$1" = false ]; then
        [ -z "$digest" ] || rm -f "$offer"
    elif [ "$mode" != install ]; then
        cp "$work/status" "$offer.new" && mv "$offer.new" "$offer" || exit 1
    fi
    mv "$work/status" "$status"
}
valid_manifest(){
    jq -se 'length==1 and (.[0] | .schema==1 and
      (.sequence|type=="number" and .==floor and .>0 and .<=2147483647) and
      (.sha256|type=="string" and length==64 and (explode|all(.[];(.>=48 and .<=57) or (.>=97 and .<=102)))) and
      (.version|type=="string" and length>0 and length<=40 and (explode|all(.[];(.>=48 and .<=57) or (.>=65 and .<=90) or (.>=97 and .<=122) or .==45 or .==46))))' "$work/update.json" >/dev/null
}
if [ "$mode" = install ]; then
    echo 'Обновление · [1/6] Сверяю выпуск с последней проверкой' > /tmp/xray-smart-job-status
    offered=$(jq -r --argjson current "$(cat "$ROOT/release-sequence")" 'select(.available==true and .sequence>$current)|.digest' "$offer" 2>/dev/null || true)
    [ -n "$offered" ] && [ "$offered" = "$pin" ] || { echo 'Версия не совпадает с ночной проверкой.'; exit 1; }
fi
got=no
ports=$(smart_ports)
for via in $ports; do
    rm -f "$work/update.json"
    if smart_get "$via" --connect-timeout 4 --max-time 12 --max-filesize 4096 "$base/update.json" -o "$work/update.json" && valid_manifest; then got=yes; break; fi
done
[ "$got" = yes ] || { report false 'Не удалось получить данные о версии с GitHub.';exit 1; }
read -r version digest sequence <<MANIFEST
$(jq -r '[.version,.sha256,.sequence]|@tsv' "$work/update.json")
MANIFEST
current=$(cat "$ROOT/release-sequence")
case "$current" in ''|*[!0-9]*) report false 'Повреждён номер установленной версии.'; exit 1;; esac
if [ "$sequence" -lt "$current" ];then
    report false 'Получен устаревший выпуск. Установка отменена.'
    exit 1
fi
if [ "$sequence" -eq "$current" ]; then report false 'Установлена актуальная версия Xray Smart.';exit 0; fi
if [ "$mode" != install ]; then report true "Доступна версия $version"; exit 0; fi
if [ "$pin" != "$digest" ] || [ "$(jq -r .sequence "$offer")" != "$sequence" ] || [ "$(jq -r .version "$offer")" != "$version" ];then
    report false 'Выпуск изменился. Нажми «Проверить» ещё раз.'
    exit 1
fi
smart_storage_ready
echo 'Обновление · [2/6] Загружаю установщик' > /tmp/xray-smart-job-status
got=no
failure='Не удалось загрузить установщик. Текущая версия сохранена.'
for via in $ports; do
    rm -f "$work/install.sh"
    if smart_get "$via" --connect-timeout 5 --max-time 45 --max-filesize 1048576 "$base/install.sh" -o "$work/install.sh"; then
        echo 'Обновление · [3/6] Проверяю SHA-256' > /tmp/xray-smart-job-status
        if [ "$(sha256sum "$work/install.sh" | cut -d ' ' -f1)" != "$pin" ]; then
            failure='SHA-256 установщика не совпадает. Установка отменена.'
            break
        fi
        sh -n "$work/install.sh" || { failure='Ошибка синтаксиса установщика. Установка отменена.'; break; }
        got=yes
        break
    fi
done
[ "$got" = yes ] || { report true "$failure"; exit 1; }
echo 'Обновление · [4/6] SHA-256 совпадает. Сохраняю настройки' > /tmp/xray-smart-job-status
sh -n "$SYSTEM/installer.sh" || { report true 'Не удалось проверить установщик для отката.'; exit 1; }
cp "$SYSTEM/installer.sh" "$work/previous.sh"
old_sha=$(sha256sum "$work/previous.sh" | cut -d ' ' -f1)
if XRAY_LUCI_UPDATE=1 XRAY_SMART_UPDATER=1 sh "$work/install.sh" repair-components &&
   [ "$(cat "$ROOT/version")" = "$version" ] &&
   [ "$(sha256sum "$SYSTEM/installer.sh" | cut -d ' ' -f1)" = "$pin" ]; then
    echo "$sequence" > "$ROOT/release-sequence"
    report false "Установлена версия $version · SHA-256 совпадает"
else
    if XRAY_SMART_ROLLBACK=1 XRAY_SMART_UPDATER=1 sh "$work/previous.sh" repair-components &&
       [ "$(sha256sum "$SYSTEM/installer.sh" | cut -d ' ' -f1)" = "$old_sha" ]; then
        echo "$current" > "$ROOT/release-sequence"
        report false 'Ошибка обновления. Возвращён прежний установщик. Проверь службу.'
    else
        report false 'Не удалось подтвердить откат. Проверь службу и запусти диагностику.'
    fi
    exit 1
fi
XRAY_GITHUB
    chmod 700 "$SYSTEM/github-update.sh"
    cat > "$SYSTEM/midnight.sh" <<'XRAY_MIDNIGHT'
#!/bin/sh
umask 077
# Cron uses router time. Only run network checks at midnight UTC.
stamp=$(date -u +%Y%m%d-%H%M) || exit 1
case "$stamp" in ????????-0000) ;; *) exit 0 ;; esac
once=/tmp/xray-smart-daily
[ "$(cat "$once" 2>/dev/null)" != "$stamp" ] || exit 0
tmp=$(mktemp /tmp/xray-smart-stamp.XXXXXX) || exit 1
printf '%s\n' "$stamp" > "$tmp" && mv -f "$tmp" "$once" || { rm -f "$tmp"; exit 1; }
echo "--- $stamp UTC · daily ---"
SYSTEM=/usr/libexec/xray-smart
sh "$SYSTEM/github-update.sh" daily || echo "$(date -Iseconds) Ошибка проверки Xray Smart на GitHub" >> /tmp/xray-smart-manager.log
sh "$SYSTEM/core.sh" check
[ ! -s /etc/xray-smart/links.txt ] || sh "$SYSTEM/geo-update.sh"
XRAY_MIDNIGHT
    chmod 700 "$SYSTEM/midnight.sh"
    cat > "$SYSTEM/core.sh" <<'XRAY_CORE_UPDATE'
#!/bin/sh
set -eu
umask 077
[ ! -d /tmp/xray-smart-manager-update.lock ] || exit 0

ROOT=/etc/xray-smart
SYSTEM=/usr/libexec/xray-smart
. "$SYSTEM/runtime.sh"
LOCK=/tmp/xray-smart-core.lock
status_message() { printf '%s\n' "$*" > "$ROOT/core-update-message"; printf '%s\n' "$*"; }
log() { status_message "$*"; printf '%s core: %s\n' "$(date '+%F %T')" "$*" >> "$ROOT/manager.log"; }
[ ! -d /tmp/xray-smart-update.lock ] && [ ! -d /tmp/xray-smart-restore.lock ] || { log 'Дождись операции с базами или бэкапом.'; exit 1; }
mkdir "$LOCK" 2>/dev/null || { log 'Операция с ядром уже идёт.'; exit 1; }
touch "$LOCK/owner.$$" || { rmdir "$LOCK"; exit 1; }
work=$(mktemp -d /tmp/xray-smart-core.XXXXXX) || { rm -f "$LOCK/owner.$$"; rmdir "$LOCK"; exit 1; }
changed=no; success=no
cleanup() {
    code=$?
    trap - EXIT HUP INT TERM
    set +e
    if [ "$changed" = yes ] && [ "$success" != yes ]; then
        rm -f /tmp/xray-smart-core-version
        if cmp -s "$work/xray.old" /usr/bin/xray;then
            : # No replacement, keep the running process.
        elif cp -p "$work/xray.old" /usr/bin/xray.rollback && mv -f /usr/bin/xray.rollback /usr/bin/xray;then
            touch "$ROOT/core-repair"
            log 'Ядро возвращено. Для согласования с apk нажми «Восстановить пакет».'

            if [ -f "$ROOT/enabled" ];then
                XS_RELOAD=1 /etc/init.d/xray-smart restart >/dev/null 2>&1 && smart_wait ||
                    log 'Прежний бинарник восстановлен, запуск службы не подтверждён. Открой диагностику.'
            fi
        else
            rm -f /usr/bin/xray.rollback
            log 'Ошибка отката ядра. Проверь свободное место и данные для диагностики.'
        fi
    fi
    rm -rf "$work"; rm -f "$LOCK/owner.$$"; rmdir "$LOCK" 2>/dev/null || true
    if [ "$changed" = yes ] && [ -f "$ROOT/enabled" ] && smart_running; then XRAY_HEALTH_FORCE=1 sh "$SYSTEM/health.sh" >/dev/null 2>&1 || true; fi
    exit "$code"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
# Resolve by package name so apk can authenticate the payload against the repository index.
progress(){ printf 'Обновление · %s\n' "$1" > /tmp/xray-smart-job-status; }
apk_error(){
    cat "$work/apk.log"
    if grep -Eiq 'untrusted|signature|BAD archive|BAD checksum|integrity' "$work/apk.log";then
        log 'apk не подтвердил подпись или целостность пакета. Проверь ключи и репозитории OpenWrt.'
    elif grep -Eiq 'no space left|not enough space' "$work/apk.log";then
        log 'Недостаточно места для обновления ядра.'
    else log "$1";fi
    exit 1
}
read_status(){
    installed=$(/usr/bin/xray version | head -n 1)
    [ -n "$installed" ] || return 1
    policy=$(apk policy xray-core) || return 1
    updates=$(apk version -l '<' xray-core) || return 1
    available=false
    printf '%s\n' "$updates" | grep -q '^xray-core-' && available=true
    jq -n --arg installed "$installed" --arg policy "$policy" --argjson update "$available" \
        '{installed:$installed,repository:$policy,update_available:$update}' > "$work/status" || return 1
    mv "$work/status" "$ROOT/core-status.json"
    date -Iseconds > "$ROOT/last-core-check"
}
[ "${1:-check}" != update ] || progress '1/4 · Проверяю репозитории OpenWrt'
smart_apk update > "$work/apk.log" 2>&1 || apk_error 'Индексы OpenWrt недоступны. Ядро не менялось.'
cat "$work/apk.log"
read_status || { log 'Не удалось определить установленную и доступную версии Xray.';exit 1; }
printf '%s\n' "$installed" "$policy"
[ "${1:-check}" = update ] || exit 0
verb=upgrade
if [ "$available" != true ];then
    [ -f "$ROOT/core-repair" ] || { log 'В подключённых репозиториях более новой версии нет.'; exit 0; }
    verb=fix
fi
progress '2/4 · Проверяю план обновления xray-core'
set -- xray-core
if [ "$verb" = upgrade ] && apk upgrade --help 2>&1 | grep -q -- '--preupgrade\[';then set -- --no-preupgrade "$@";fi
apk "$verb" --simulate "$@" > "$work/apk.log" 2>&1 || apk_error 'apk отклонил план обновления ядра. Подробности в данных для диагностики.'
cat "$work/apk.log"
if [ "$verb" = fix ] && ! grep -Eq '^\([0-9]+/[0-9]+\) Reinstalling xray-core ' "$work/apk.log";then
    log 'apk не подтвердил переустановку xray-core. Проверь доступность исходного пакета.'
    exit 1
fi
if grep -E '^\([0-9]+/[0-9]+\)' "$work/apk.log" | grep -Ev ' (Upgrading|Reinstalling) xray-core ' >/dev/null;then
    log 'План apk затрагивает другие пакеты. Обновление остановлено до изменения системы.'
    exit 1
fi
cp -p /usr/bin/xray "$work/xray.old" || { log 'Не удалось сохранить прежнее ядро в /tmp. Проверь свободную память.';exit 1; }
progress '3/4 · Скачиваю и устанавливаю xray-core'
# Keep Xray running for the proxy fallback. Retry only failed downloads before any replacement.
changed=yes
unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY all_proxy NO_PROXY no_proxy
done_apk=no
for via in $(smart_ports);do
    if [ "$via" != 0 ];then
        proxy=http://127.0.0.1:$via
        export HTTP_PROXY=$proxy HTTPS_PROXY=$proxy http_proxy=$proxy https_proxy=$proxy
    fi
    if apk "$verb" "$@" > "$work/apk.log" 2>&1;then done_apk=yes;break;fi
    grep -Eiq 'signature|untrusted|no space left|checksum|integrity' "$work/apk.log" && break
    grep -Eiq 'fetch|download|network|timeout|timed out|connect|temporary error|resolve|unreachable' "$work/apk.log" || break
    cmp -s "$work/xray.old" /usr/bin/xray || break
    [ "$(apk policy xray-core 2>/dev/null)" = "$policy" ] || break
    cat "$work/apk.log"
done
[ "$done_apk" = yes ] || apk_error 'apk не смог обновить Xray. Подробности в данных для диагностики.'
cat "$work/apk.log"
if cmp -s "$work/xray.old" /usr/bin/xray;then
    [ "$verb" != fix ] || { log 'После переустановки файл не изменился. Сверка пакета не подтверждена.';exit 1; }
    changed=no
    read_status || { log 'Не удалось подтвердить обновление в apk.';exit 1; }
    [ "$available" = false ] || { log 'apk оставил прежнее ядро. Проверь ограничения версии и приоритет репозиториев.';exit 1; }
    date -Iseconds > "$ROOT/last-core-update"
    rm -f "$ROOT/core-repair"
    status_message 'Обновлена ревизия пакета. Бинарник не изменился, перезапуск не нужен.'
    exit 0
fi
rm -f /tmp/xray-smart-core-version
progress '4/4 · Проверяю конфигурацию и запуск ядра'
/etc/init.d/xray disable >/dev/null 2>&1 || true
if [ -s "$ROOT/config.json" ];then GOMAXPROCS=1 XRAY_LOCATION_ASSET="$ROOT/geo" /usr/bin/xray run -test -c "$ROOT/config.json";fi
if [ -f "$ROOT/enabled" ]; then
    XS_RELOAD=1 /etc/init.d/xray-smart restart
    smart_wait && sleep 1 && smart_running || { log 'Ядро не запустилось с текущим конфигом.'; exit 1; }
fi
success=yes
date -Iseconds > "$ROOT/last-core-update"
rm -f "$ROOT/core-repair" "$ROOT/core-status.json"
read_status || { log 'Ядро установлено. Нажми «Проверить» для повторного чтения версии.'; exit 0; }
status_message "Обновление завершено: $installed"
XRAY_CORE_UPDATE
    cat > "$SYSTEM/status.sh" <<'XRAY_STATUS'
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
XRAY_STATUS
    cat > "$SYSTEM/web-job.sh.new" <<'XRAY_WEB_JOB'
#!/bin/sh
umask 077
action=${1:-}
path=${2:-}
case "$action" in
    diagnose|manager-check|dat-check|enable|disable|restart|update-geo|uninstall|core-check|core-update|reset-settings|manager-update|switch-link|select-link) ;;
    sub-vless|sub-json|sub-json-use|sub-json-rename|sub-json-delete|sub-list|sub-apply|sub-import|sub-refresh|sub-forget|sub-manual|sub-use|set-dns|set-health-settings|set-exclusions|set-routes|import-backup|add-link|set-link|delete-link) ;;
    *) rmdir /tmp/xray-smart-web-job.lock 2>/dev/null; exit 2 ;;
esac
finish_job(){
    code=$?
    if [ "$code" != 0 ];then
        reason=$(head -c 1024 /tmp/xray-smart-job-status 2>/dev/null)
        printf '%s %s (код %s) %s\n' "$(date -Iseconds)" "$action" "$code" "$reason" >> /tmp/xray-smart-manager.log
    fi
    rm -f /tmp/xray-smart-web-payload /tmp/xray-smart-web-job.lock/owner.$$; rmdir /tmp/xray-smart-web-job.lock 2>/dev/null || true
}
trap finish_job EXIT
trap 'exit 1' HUP INT TERM
touch /tmp/xray-smart-web-job.lock/owner.$$ || exit 1
printf 'Выполняется: %s\n' "$action" > /tmp/xray-smart-job-status
case "$action" in
    diagnose)
        rm -f /tmp/xray-smart-diagnostic.txt /tmp/xray-smart-diagnostic.meta
        message=$(/usr/libexec/xray-smart/actions.sh "$action"); result=$?
        if [ "$result" = 0 ]; then
            printf 'Готово: %s\n' "$message" > /tmp/xray-smart-job-status
        else echo 'Ошибка: не удалось завершить диагностику.' > /tmp/xray-smart-job-status; fi
        exit "$result" ;;
    sub-vless|sub-json|sub-json-use|sub-json-rename|sub-json-delete|sub-list|sub-apply|sub-import|sub-refresh|sub-forget|sub-manual|sub-use)
        sh /usr/libexec/xray-smart/subscription.sh "$action" >/dev/null 2>&1; result=$?
        if [ "$result" = 0 ]; then prefix=Готово; else prefix=Ошибка; fi
        printf '%s: %s\n' "$prefix" "$(cat /tmp/xray-smart-sub-status 2>/dev/null || echo 'Проверь подписку.')" > /tmp/xray-smart-job-status
        exit "$result" ;;
    manager-update)
        rm -f /tmp/xray-smart-github.json
        sh /usr/libexec/xray-smart/github-update.sh install "$(cat /tmp/xray-smart-web-payload)"; result=$?
        if [ "$result" = 0 ]; then
            echo 'Готово: manager-update'
        else
            reason=$(jq -r '.message // empty' /tmp/xray-smart-github.json 2>/dev/null)
            echo "Ошибка: ${reason:-проверь журнал обновления.}"
        fi > /tmp/xray-smart-job-status
        exit "$result" ;;
    core-check|core-update)
        rm -f /etc/xray-smart/core-update-message
        /usr/libexec/xray-smart/actions.sh "$action"; result=$?
        if [ "$result" != 0 ];then
            reason=$(cat /etc/xray-smart/core-update-message 2>/dev/null)
            printf 'Ошибка: %s\n' "${reason:-Скачай данные для диагностики.}" > /tmp/xray-smart-job-status
            exit "$result"
        fi ;;
    dat-check|update-geo)
        rm -f /tmp/xray-smart-geo-message
        /usr/libexec/xray-smart/actions.sh "$action"; result=$?
        if [ "$result" != 0 ] && [ -s /tmp/xray-smart-geo-message ]; then
            printf 'Ошибка: %s\n' "$(cat /tmp/xray-smart-geo-message)" > /tmp/xray-smart-job-status
            exit "$result"
        fi ;;
    switch-link|select-link)
        message=$(/usr/libexec/xray-smart/actions.sh "$action" "$path"); result=$?
        echo "$message"
        if [ "$result" = 0 ]; then prefix=Готово; else prefix=Ошибка; fi
        printf '%s: %s\n' "$prefix" "${message:-Скачай данные для диагностики.}" > /tmp/xray-smart-job-status
        exit "$result" ;;
    set-link) /usr/libexec/xray-smart/actions.sh set-link "$2" /tmp/xray-smart-web-payload; result=$? ;;
    delete-link)
        message=$(/usr/libexec/xray-smart/actions.sh delete-link "$2");result=$?
        printf '%s\n' "${message:-Удаление не завершено. Проверь список ключей.}"
        if [ "$result" != 0 ];then
            printf 'Ошибка: %s\n' "${message:-Обнови список ключей и повтори удаление.}" > /tmp/xray-smart-job-status
            exit "$result"
        fi ;;
    set-dns)
        message=$(/usr/libexec/xray-smart/actions.sh set-dns /tmp/xray-smart-web-payload);result=$?
        if [ "$result" = 0 ];then prefix=Готово;else prefix=Ошибка;fi
        printf '%s: %s\n' "$prefix" "${message:-Проверь настройки DNS.}" > /tmp/xray-smart-job-status
        exit "$result" ;;
    set-exclusions)
        message=$(/usr/libexec/xray-smart/actions.sh "$action" /tmp/xray-smart-web-payload);result=$?
        if [ "$result" = 0 ];then printf 'Готово: %s\n' "$message";else printf 'Ошибка: %s\n' "${message:-Сбой при сохранении исключений.}";fi > /tmp/xray-smart-job-status
        exit "$result" ;;
    set-health-settings|set-routes|import-backup|add-link) /usr/libexec/xray-smart/actions.sh "$action" /tmp/xray-smart-web-payload; result=$? ;;
    *) /usr/libexec/xray-smart/actions.sh "$action"; result=$? ;;
esac
rm -f /tmp/xray-smart-web-payload
if [ "$result" -eq 0 ]; then
    printf 'Готово: %s\n' "$action" > /tmp/xray-smart-job-status
else
    printf 'Ошибка: %s. Скачай данные для диагностики.\n' "$action" > /tmp/xray-smart-job-status
fi
exit "$result"
XRAY_WEB_JOB
    sh -n "$SYSTEM/web-job.sh.new"
    chmod 700 "$SYSTEM/web-job.sh.new"
    mv -f "$SYSTEM/web-job.sh.new" "$SYSTEM/web-job.sh"
    chmod 700 "$SYSTEM/core.sh" "$SYSTEM/status.sh" "$SYSTEM/web-job.sh"
    cat > "$SYSTEM/backup.sh" <<'XRAY_BACKUP'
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
XRAY_BACKUP
    cat > "$SYSTEM/endpoints.sh" <<'XRAY_ENDPOINTS'
#!/bin/sh
# Exempt only matching TCP/UDP endpoints from configured VLESS outbounds, not whole devices.
set -eu
. /usr/libexec/xray-smart/runtime.sh
ROOT=/etc/xray-smart
CACHE=/tmp/xray-smart-endpoints
[ ! -L "$CACHE" ] || exit 1
mkdir -p "$CACHE";chmod 700 "$CACHE"
now=$(date +%s)
# Cache only the fingerprint. Expiring VPN exceptions invalidate it early.
fingerprint=$(sha256sum "$ROOT/config.json" "$ROOT/exclusions.json") || exit 1
if [ -s "$CACHE/stamp" ] && [ -f "$CACHE/4.nft" ] && [ -f "$CACHE/6.nft" ] &&
   read -r since expires < "$CACHE/stamp" && [ "$now" -ge "$since" ] && [ "$now" -lt "$expires" ] &&
   [ "$(cat "$CACHE/fingerprint" 2>/dev/null)" = "$fingerprint" ];then exit 0;fi
key=$(jq -c --argjson now "$now" --slurpfile bypass "$ROOT/exclusions.json" '[.outbounds[]?|select(.protocol=="vless")|(.streamSettings.network // "tcp") as $net|(.settings.vnext // [.settings])[]|{host:.address,port:.port,proto:(if ($net=="quic" or $net=="kcp" or $net=="mkcp" or $net=="hysteria") then "udp" else "tcp" end)}] + [$bypass[0][]?|select((.until==0 or .until>$now) and (.id|startswith("vpn:")))|.id|split(":")|{proto:.[1],host:.[2],port:(.[3]|tonumber)}]|unique' /etc/xray-smart/config.json)
printf '%s' "$key" | jq -e 'length>0 and length<=128 and all(.[];
 (.proto=="tcp" or .proto=="udp") and (.host|type=="string" and length>0 and length<=253 and (explode|all(.[]; (.>=48 and .<=57) or (.>=65 and .<=90) or (.>=97 and .<=122) or .==45 or .==46 or .==58))) and
 (.port|type=="number" and .==floor and .>=1 and .<=65535))' >/dev/null
saved=$(cat "$CACHE/key" 2>/dev/null || true)
if ! mkdir "$CACHE/lock" 2>/dev/null;then
    [ "$saved" = "$key" ] && [ -f "$CACHE/4.nft" ] && [ -f "$CACHE/6.nft" ] && exit 0
    exit 1
fi
work=$(mktemp -d "$CACHE/new.XXXXXX") || { rmdir "$CACHE/lock"; exit 1; }
trap 'rm -rf "$work";rmdir "$CACHE/lock" 2>/dev/null || true' EXIT HUP INT TERM
[ -s "$CACHE/addresses.json" ] && cp "$CACHE/addresses.json" "$work/old.json" || echo '[]' > "$work/old.json"
printf '%s' "$key" > "$work/targets"
jq -r 'map(.host)|unique[]' "$work/targets" > "$work/hosts"
resolve(){
    smart_timeout 4 nslookup "$1" 2>/dev/null |
      awk -v host="$1" '/^[[:space:]]*Name:/{answer=1;next} answer && /^[[:space:]]*Address[[:space:]:0-9]/{sub(/^[[:space:]]*Address([[:space:]]+[0-9]+)?:[[:space:]]*/, "");print host,$1}'
}
workers=$(smart_probes);n=0
: > "$work/answers.0"
while read -r host; do
    case "$host" in *:*|-*) continue;; *[!0-9.]*) ;; *) continue;; esac
    n=$((n+1))
    resolve "$host" > "$work/answers.$n" &
    if [ $((n%workers)) -eq 0 ];then wait;fi
done < "$work/hosts"
wait
jq -Rnc --slurpfile targets "$work/targets" --argjson now "$now" --slurpfile old "$work/old.json" '
      def ipv4: split(".") as $o | ($o|length)==4 and all($o[];length>0 and length<=3 and (length==1 or (startswith("0")|not)) and (explode|all(.[];.>=48 and .<=57)) and (tonumber<=255));
      def ipv6: length>0 and (explode|all(.[];(.>=48 and .<=57) or (.>=65 and .<=70) or (.>=97 and .<=102) or .==58)) and contains(":") and (contains(":::")|not) and
        (split("::")|length)<=2 and all(split(":")[];length<=4) and
        (if contains("::") then (split(":")|map(select(length>0))|length)<8 else (split(":")|length)==8 end);
      (reduce inputs as $row ({};($row|split(" ")) as $p | .[$p[0]]+=[$p[1]])) as $answers |
      (reduce $old[0][] as $o ({};if ($o.at<=$now and ($now-$o.at)<86400) then .[$o.host]+=[$o] else . end)) as $prev |
      [$targets[0][] | .host as $host | .port as $port | .proto as $proto |
       ([$host,$answers[$host][]?]|map(strings|select(ipv4 or ipv6))|unique) as $found |
       ([$found[]|{host:$host,port:$port,ip:.,at:$now}]+[$prev[$host][]?|select(.port==$port and .proto==$proto)]) |
       group_by(.ip)|map(max_by(.at))|.[]|.proto=$proto]
    ' "$work"/answers.* > "$work/addresses.json"
if jq -e 'length==0' "$work/addresses.json" >/dev/null; then exit 1;fi
# Reserve one conntrack bit. The exemption follows the connection until close,
# even if a DNS refresh or manager restart changes the endpoint address set.
jq -r '.[]|select(.ip|contains(":")|not)|"  ip daddr \(.ip) \(.proto) dport \(.port) ct mark set ct mark | 0x20000000 counter return"' "$work/addresses.json" > "$work/4.nft"
jq -r '.[]|select(.ip|contains(":"))|"  ip6 daddr \(.ip) \(.proto) dport \(.port) ct mark set ct mark | 0x20000000 counter return"' "$work/addresses.json" > "$work/6.nft"
expires=$(jq -r --argjson now "$now" '[$now+60, (.[]?|select(.until>$now and (.id|startswith("vpn:")))|.until)]|min' "$ROOT/exclusions.json")
[ "$fingerprint" = "$(sha256sum "$ROOT/config.json" "$ROOT/exclusions.json")" ] || exit 1
rm -f "$CACHE/stamp"
for file in addresses.json 4.nft 6.nft;do mv "$work/$file" "$CACHE/$file";done
printf '%s' "$key" > "$CACHE/key";printf '%s\n' "$now" > "$CACHE/last"
printf '%s' "$fingerprint" > "$CACHE/fingerprint"
printf '%s %s\n' "$now" "$expires" > "$work/stamp"
mv "$work/stamp" "$CACHE/stamp"
XRAY_ENDPOINTS
    chmod 700 "$SYSTEM/endpoints.sh"
    cat > "$SYSTEM/health-settings.uc" <<'XRAY_HEALTH_SETTINGS'
'use strict';
import {readfile,writefile} from 'fs';
let defaults={active_interval:15,reserve_interval:60,switch_cooldown:300,improvement_percent:30,improvement_ms:100,pause_minutes:30,stable_rounds:3};
let op=ARGV[0];
if(op=='defaults'){print(defaults);exit(0);}
let body=json(readfile(ARGV[1])||'{}');if(type(body)!='object')die('Нужен объект настроек');
let limits={active_interval:[5,300],reserve_interval:[15,3600],switch_cooldown:[0,3600],improvement_percent:[10,90],improvement_ms:[20,2000],pause_minutes:[1,1440],stable_rounds:[2,10]};
let result={};
for(let name,value in defaults){let v=body[name]??value;let r=limits[name];if(type(v)!='int'||v<r[0]||v>r[1])die('Неверное значение '+name);result[name]=v;}
if(result.reserve_interval<result.active_interval)die('Резервные узлы проверяются не чаще активного');
if(writefile(ARGV[2],result)==null)die('Не удалось сохранить');
XRAY_HEALTH_SETTINGS
    [ -f "$ROOT/health-settings.json" ] || ucode "$SYSTEM/health-settings.uc" defaults > "$ROOT/health-settings.json"
    ucode "$SYSTEM/health-settings.uc" validate "$ROOT/health-settings.json" "$ROOT/health-settings.json.new"
    if cmp -s "$ROOT/health-settings.json.new" "$ROOT/health-settings.json"; then rm -f "$ROOT/health-settings.json.new";else mv "$ROOT/health-settings.json.new" "$ROOT/health-settings.json";fi
    cat > "$SYSTEM/health.sh.new" <<'XRAY_HEALTH'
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
XRAY_HEALTH
    chmod 700 "$SYSTEM/health.sh.new"
    mv -f "$SYSTEM/health.sh.new" "$SYSTEM/health.sh"
    chmod 700 "$SYSTEM/geo-update.sh" "$SYSTEM/backup.sh"

}

install_web() {
    rpc_changed=no
    cat > /usr/share/rpcd/ucode/xray-smart.new <<'XRAY_WEB'
'use strict';
import { readfile, unlink, access, open, popen, mkdir, rmdir, stat, writefile } from 'fs';
const root = '/etc/xray-smart/';
function parse(raw, fallback) { try { return json(raw); } catch (e) { return fallback; } }
function command(cmd) {
    let p = popen(cmd + ' 2>/dev/null');
    if (!p) return null;
    let out = p.read('all'); let code = p.close();
    return code == 0 ? out : null;
}
function queued(action, data, index) {
    if (access(root+'.restore-pending')) return {ok:false,message:'Ожидается восстановление настроек. Проверь свободное место и повтори через минуту.'};
    if (access('/tmp/xray-smart-update.lock') || access('/tmp/xray-smart-restore.lock') || access('/tmp/xray-smart-core.lock') || access('/tmp/xray-smart-manager-update.lock'))
        return {ok:false,message:'Дождись текущего обновления или восстановления.'};
    if (!mkdir('/tmp/xray-smart-web-job.lock',0o700)) return {ok:false,message:'Другая операция ещё выполняется.'};
    if (data != null) {
        unlink('/tmp/xray-smart-web-payload');
        let fp = open('/tmp/xray-smart-web-payload','wx',0o600);
        if (!fp) { rmdir('/tmp/xray-smart-web-job.lock'); return {ok:false,message:'Не удалось создать временный файл.'}; }
        let ok = fp.write(data) == length(data); fp.close();
        ok = ok && readfile('/tmp/xray-smart-web-payload') == data;
        if (!ok) { unlink('/tmp/xray-smart-web-payload'); rmdir('/tmp/xray-smart-web-job.lock'); return {ok:false,message:'Не удалось полностью записать запрос. Проверь свободное место на роутере.'}; }
    }
    // action and index are exclusively validated literals/integers, never user shell text.
    let suffix = index != null ? ' ' + index : '';
    let result = system(['/bin/sh','-c','(umask 077; /bin/sh /usr/libexec/xray-smart/web-job.sh ' + action + suffix + ' >/dev/null 2>&1) </dev/null >/dev/null 2>&1 &']);
    if (result != 0) { unlink('/tmp/xray-smart-web-payload'); rmdir('/tmp/xray-smart-web-job.lock'); return {ok:false,message:'Не удалось запустить операцию.'}; }
    return {ok:true};
}
function copyError(){ return {ok:false,message:'Передача копии прервана. Повтори операцию.'}; }
function savePart(p,token,data){
    if (length(token)!=36) return false;
    unlink(p);
    let f=open(p,'wx',0o600);
    if (!f) return false;
    let ok=f.write(token+data)==length(data)+36;
    f.close();
    if (!ok) unlink(p);
    return ok;
}
function loadPart(p,token){
    let st=stat(p);
    if (!st || time()-st.mtime>120 || length(token)!=36 || st.size>2097188) return null;
    let data=readfile(p);
    return data && substr(data,0,36)==token ? substr(data,36) : null;
}
function link_path(){
    let parked=access(root+'subscription.json')||length(parse(readfile(root+'profile.json')||'[]',[]))>0;
    return root+(parked?'manual-links.txt':'links.txt');
}
function link_revision(path){
    let st=stat(path);
    return st ? path+':'+st.inode+':'+st.size+':'+st.mtime : '';
}
return {
 'xray-smart': {
    healthSettings:{call:function(){return parse(readfile(root+'health-settings.json')||'{}',{});}},
    setDNS:{args:{data:''},call:function(req){let v=req.args.data;if(type(v)!='string'||length(v)>6144||type(parse(v,null))!='object')return {ok:false,message:'Проверь параметры DNS'};return queued('set-dns',v,null);}},
    setHealthSettings:{args:{data:''},call:function(req){let v=req.args.data;if(type(v)!='string'||length(v)>2048||type(parse(v,null))!='object')return {ok:false,message:'Неверные настройки проверок'};return queued('set-health-settings',v,null);}},
    devices:{call:function(){return parse(command('ucode /usr/libexec/xray-smart/devices.uc list')||'{}',{});}},
    setExclusions:{args:{data:''},call:function(req){let v=req.args.data;if(type(v)!='string'||length(v)>20000||type(parse(v,null))!='array')return {ok:false,message:'Неверные исключения'};return queued('set-exclusions',v,null);}},
    diagnosticReport:{args:{offset:0,token:''},call:function(req){
        let a=req.args, p='/tmp/xray-smart-diagnostic.txt', st=stat(p);
        let token=split(readfile('/tmp/xray-smart-diagnostic.meta')||'', '\n')[0];
        let failed={ok:false,message:'Передача отчёта прервана. Запусти диагностику повторно.'};
        if (!st || !length(token) || time()-st.mtime>900 || a.offset<0 || a.offset>=st.size ||
            (a.offset>0 && a.token!=token) || access('/tmp/xray-smart-web-job.lock')) return failed;
        let f=open(p,'r');
        if (!f) return failed;
        if (a.offset && !f.seek(a.offset)) { f.close();return failed; }
        let piece=f.read(24576);
        f.close();
        if (!piece || !length(piece)) return failed;
        let next=a.offset+length(piece);
        return {ok:true,chunk:b64enc(piece),offset:next,token:token,more:next<st.size};
    }},
    diagnosticSaved:{args:{token:''},call:function(req){
        let t=req.args.token;
        if (type(t)!='string'||length(t)!=36||match(t,/[^0-9a-f-]/)||access('/tmp/xray-smart-web-job.lock'))
            return {ok:false};
        return {ok:trim(command('/bin/sh /usr/libexec/xray-smart/diagnostics.sh acknowledge '+t)||'')=='cleared'};
    }},
    status:{args:{detail:0},call:function(req) { return parse(command('/bin/sh /usr/libexec/xray-smart/status.sh'+(req.args.detail==1?'':' brief')) || '{}',{}); }},
    links:{call:function() {
        let path=link_path();
        let revision=link_revision(path);
        let s=trim(readfile(path)||'');
        return {revision:revision,links:s?split(s,'\n'):[]}; }},
    dnsSettings:{call:function(){return parse(readfile(root+'dns.json')||'{}',{});}},
    categories:{call:function() { return {routes:parse(readfile(root+'pending-routes.json')||readfile(root+'routes.json')||'{}',{}),pending:access(root+'pending-routes.json'),
        geosite:parse(readfile(root+'geosite-catalog.json')||'[]',[]),geoip:parse(readfile(root+'geoip-catalog.json')||'[]',[])}; }},
    core:{call:function() { return parse(readfile(root+'core-status.json')||'{}',{}); }},
    configuration:{call:function() {
        let raw=command("jq 'del(.dns.hosts) | .dns.servers=[.dns.servers[]? | if type==\"object\" then .address else . end | if startswith(\"https://\") then \"DoH (скрыто)\" else . end] | (.outbounds[]? | select(.protocol==\"vless\") | .settings) |= (if has(\"vnext\") then (.vnext[]?.users[]?.id)=\"MASKED\" else .id=\"MASKED\" end) | (.outbounds[]? | select(.protocol==\"vless\") | .streamSettings.realitySettings.publicKey)=\"MASKED\" | (.outbounds[]? | select(.protocol==\"vless\") | .streamSettings.realitySettings.shortId)=\"MASKED\"' /etc/xray-smart/config.json");
        if (!raw) return {ok:false,message:'Конфигурация ещё не создана.'};
        let routes=parse(readfile(root+'pending-routes.json')||readfile(root+'routes.json')||'{}',{});
        let categories={};
        for (let name in ['block','direct','proxy']) categories[name]={geosite:routes[name]?.geosite||[],geoip:routes[name]?.geoip||[]};
        return {ok:true,configuration:parse(raw,{}),configured_categories:categories,pending:access(root+'pending-routes.json')};
    }},
    upgrade:{args:{digest:''},call:function(req){
        let v=req.args.digest;
        if(type(v)!='string'||length(v)!=64||!match(v,/^[a-f0-9]{64}$/))return {ok:false,message:'Неверная сумма выпуска'};
        let offer=parse(readfile(root+'github-offer.json')||'{}',{});
        if(!offer.available||offer.digest!=v||offer.sequence<=int(readfile(root+'release-sequence')||'0'))return {ok:false,message:'Сначала проверь обновления.'};
        return queued('manager-update',v,null);
    }},
    control:{args:{action:''},call:function(req) {
        let a=req.args.action;
        if (index(['diagnose','manager-check','dat-check','enable','disable','restart','update-geo','uninstall','core-check','core-update','reset-settings','switch-link'],a) < 0) return {ok:false,message:'Недопустимая операция.'};
        return queued(a,null,null);
    }},
    setLink:{args:{index:0,link:''},call:function(req) {
        let i=req.args.index, v=req.args.link;
        if (type(i)!='int'||i<1||i>64||type(v)!='string'||length(v)>2048||!match(v,/^vless:\/\/[^\r\n]+$/)) return {ok:false,message:'Нужна однострочная VLESS-ссылка.'};
        return queued('set-link',v+'\n',i);
    }},
    addLink:{args:{link:''},call:function(req) {
        let v=req.args.link;
        if (type(v)!='string'||length(v)>2048||!match(v,/^vless:\/\/[^\r\n]+$/)) return {ok:false,message:'Нужна однострочная VLESS-ссылка.'};
        return queued('add-link',v+'\n',null);
    }},
    selectLink:{args:{index:0},call:function(req) {
        let i=req.args.index;
        if (type(i)!='int'||i<1||i>64) return {ok:false,message:'Неверный номер ключа.'};
        return queued('select-link',null,i);
    }},
    deleteLink:{args:{index:0,expected:''},call:function(req) {
        let i=req.args.index;
        if (type(i)!='int'||i<1||i>64) return {ok:false,message:'Неверный номер ключа.'};
        if (!req.args.expected || link_revision(link_path())!=req.args.expected)
            return {ok:false,message:'Список ключей изменился. Обнови страницу.'};
        return queued('delete-link',null,i);
    }},
    setCategories:{args:{data:''},call:function(req) {
        let value=req.args.data;
        if (type(value)!='string'||length(value)>32768||type(parse(value,null))!='object') return {ok:false,message:'Неверный файл маршрутов или больше 32 КБ.'};
        return queued('set-routes',value,null);
    }},
    subscription:{call:function(){
        let activeMeta=readfile(root+'subscription.json');
        let saved=parse(readfile(root+'saved-subscription.json')||'{}',{});
        let meta=activeMeta ? parse(activeMeta,{}) : (saved.meta||{});
        let profile=parse(readfile(root+'profile.json')||'[]',[]);
        let manualJSON=length(profile)>0 && profile[0].manualJSON==true;
        let library=[];
        for(let item in parse(readfile(root+'manual-json.json')||'[]',[]))push(library,{name:item.name,count:length(item.links)});
        return {manualJSON:manualJSON,jsonName:manualJSON?profile[0].name:'',library:library,choices:meta.choices||[],lanEntry:meta.lanEntry||'',deviceID:meta.device?.id||'',deviceOS:meta.device?.os||'',deviceModel:meta.device?.model||'',deviceVersion:meta.device?.version||'',active:!!activeMeta||(!manualJSON&&length(profile)>0),saved:!!saved.links,manual:!!trim(readfile(root+'manual-links.txt')||''),linked:!!meta.url,name:meta.name||'Из бэкапа',hwid:!!meta.hwid,customDevice:!!meta.device,userAgent:meta.userAgent||'',message:trim(readfile('/tmp/xray-smart-sub-status')||''),options:parse(readfile('/tmp/xray-smart-sub-list')||'[]',[])};
    }},
    subscriptionAction:{args:{data:''},call:function(req){
        let s=req.args.data;
        if(type(s)!='string'||length(s)>60000)return {ok:false,message:'Слишком большой профиль (до 60 000 байт)'};
        let b=parse(s,null);
        if(type(b)!='object'||type(b.action)!='string'||index(['sub-vless','sub-json','sub-json-use','sub-json-rename','sub-json-delete','sub-list','sub-apply','sub-import','sub-refresh','sub-forget','sub-manual','sub-use'],b.action)<0)return {ok:false,message:'Неверное действие'};
        return queued(b.action,s,null);
    }},
    exportBackup:{args:{offset:0,token:''},call:function(req) {
        let a=req.args, p='/tmp/xray-smart-copy-out', data, token=a.token;
        if (!a.offset) {
            if (access('/tmp/xray-smart-web-job.lock')) return {ok:false,message:'Дождись завершения текущей операции.'};
            data=command('/bin/sh /usr/libexec/xray-smart/backup.sh export -');
            if (!data || length(data)>2097152) return {ok:false,message:'Не удалось собрать копию до 2 МиБ.'};
            token=trim(readfile('/proc/sys/kernel/random/uuid')||'');
            if (length(data)>24576 && !savePart(p,token,data)) return copyError();
        } else {
            data=loadPart(p,token);
            if (!data || a.offset<0 || a.offset>=length(data)) return copyError();
        }
        let piece=substr(data,a.offset,24576), next=a.offset+length(piece);
        if(next>=length(data)) unlink(p);
        return {ok:true,chunk:b64enc(piece),offset:next,token:token,more:next<length(data)};
    }},
    importBackup:{args:{data:'',offset:0,token:'',more:false},call:function(req) {
        let a=req.args, p='/tmp/xray-smart-copy-in', token=a.token;
        if (length(a.data)>32768) return copyError();
        let value=b64dec(a.data);
        if (!value) return copyError();
        if (a.offset) {
            let prev=loadPart(p,token);
            if (!prev || length(prev)!=a.offset) return copyError();
            value=prev+value;
        } else token=trim(readfile('/proc/sys/kernel/random/uuid')||'');
        if (length(value)>2097152) return copyError();
        if (a.more) {
            if (!savePart(p,token,value)) return copyError();
            return {ok:true,token:token,offset:length(value)};
        }
        unlink(p);
        let b=parse(value,null);
        if (type(b)!='object'||b.format!='xray-smart-backup'||(b.version!=1&&b.version!=2&&b.version!=3)) return {ok:false,message:'Неверный формат бэкапа.'};
        return queued('import-backup',value,null);
    }}
 }
};
XRAY_WEB
    chmod 755 /usr/share/rpcd/ucode/xray-smart.new
    if ! cmp -s /usr/share/rpcd/ucode/xray-smart.new /usr/share/rpcd/ucode/xray-smart;then rpc_changed=yes;fi
    mv -f /usr/share/rpcd/ucode/xray-smart.new /usr/share/rpcd/ucode/xray-smart
    mkdir -p /www/luci-static/resources/view/xray-smart /usr/share/luci/menu.d /usr/share/rpcd/acl.d
    cat > /www/luci-static/resources/view/xray-smart/status.js <<'XRAY_LUCI'
'use strict';
'require view';
'require rpc';
'require poll';
'require ui';
var UI_VERSION='v1.1.5';
var call = function(method, params) { return rpc.declare({object:'xray-smart',method:method,params:params||[]}); };
var statusCall=call('status',['detail']), routesCall=call('categories'), linksCall=call('links');
var selectLink=call('selectLink',['index']), controlCall=call('control',['action']), setLink=call('setLink',['index','link']), deleteLink=call('deleteLink',['index','expected']);
var saveRoutes=call('setCategories',['data']), getCopy=call('exportBackup',['offset','token']), putCopy=call('importBackup',['data','offset','token','more']);
var devicesCall=call('devices'),setExclusions=call('setExclusions',['data']);
var setDNS=call('setDNS',['data']),dnsSettings=call('dnsSettings');
var healthSettings=call('healthSettings'),setHealthSettings=call('setHealthSettings',['data']);
var diagnosticReport=call('diagnosticReport',['offset','token']),diagnosticSaved=call('diagnosticSaved',['token']);
function notify(r) { ui.addNotification(null,E('p',{},r.message||(r.ok?'Готово':'Ошибка')),r.ok?'info':'error'); }
async function exportBackup(){
    var chunks=[],res={offset:0,token:''};
    do {
        res=await getCopy(res.offset,res.token);
        if(!res.ok)return res;
        chunks.push(Uint8Array.from(atob(res.chunk),function(c){return c.charCodeAt(0);}));
    }while(res.more);
    return {ok:true,backup:new Blob(chunks,{type:'application/json'})};
}
async function importBackup(buf){
    var bytes=new Uint8Array(buf),res={offset:0,token:''};
    do {
        var end=Math.min(res.offset+24576,bytes.length);
        var part=btoa(String.fromCharCode.apply(null,bytes.subarray(res.offset,end)));
        res=await putCopy(part,res.offset,res.token,end<bytes.length);
        if(!res.ok||end===bytes.length)return res;
        if(res.offset!==end)throw Error('Неверное смещение копии');
    }while(true);
}
function download(name,text) {
    var url=URL.createObjectURL(new Blob([text],{type:name.endsWith('.log')?'text/plain;charset=utf-8':'application/json'}));
    var a=E('a',{href:url,download:name});document.body.appendChild(a);a.click();a.remove();setTimeout(function(){URL.revokeObjectURL(url);},1000);
}
return view.extend({
 load:function(){return Promise.all([statusCall(1),routesCall(),dnsSettings().catch(function(){return {}; })]);},
 render:function(data){
    var job=E('div',{class:'xs-job'}),notice=E('div'),links=E('div'),routeGrid=E('div');
    var githubText=E('p'),upgrade=call('upgrade',['digest']),updatePending=false;
    var versions=E('small'),coreInfo=E('p'),datInfo=E('p');
    var updateNote=E('small',{'aria-live':'polite',role:'status'}),updateError='',statusOffline=false;
    var components=['Xray Smart','Ядро Xray','Базы DAT'];
    var installActions=['manager-update','core-update','update-geo'];
    function updateControls(s){
        var gh=s.github||{},locked=updatePending||!!s.busy||statusOffline;
        var valid=gh.available===true&&/^[0-9a-f]{64}$/.test(gh.digest||'');
        checks.forEach(function(b){b.disabled=locked;});
        installUpdate.hidden=!valid;installUpdate.disabled=locked||!valid;
        coreInstall.hidden=!s.core_offer;coreInstall.disabled=locked;
        datInstall.hidden=s.dat_check!=='available';datInstall.disabled=locked||!(s.nodes||[]).length;
        if(!updatePending)updateNote.textContent=statusOffline?'Нет связи с LuCI. Ожидаю ответа роутера.':updateError?updateError:s.busy?((s.job||'').startsWith('Обновление')?s.job:'Дождись завершения текущей операции.'):
            gh.available&&!valid?'Не удалось проверить данные выпуска. Нажми «Проверить» для Xray Smart.':'';
    }
    async function sendUpdate(action,digest){
        if(updatePending||latest.busy)return;
        updatePending=true;updateError='';
        updateNote.textContent='Отправляю запрос…';
        updateControls(latest);
        var failure='';
        try{
            var r=await (action==='manager-update'?upgrade(digest):controlCall(action));
            if(!r||!r.ok)failure=(r&&r.message)||'Роутер не принял запрос.';
            else{afterAction=action;wasBusy=true;}
        }catch(e){failure='Не удалось подтвердить запуск. Скачай данные для диагностики. '+String(e);}
        finally{
            await refresh();
            updatePending=false;updateError=failure;
            updateControls(latest);
            if(failure)notify({ok:false,message:failure});
        }
    }
    function installButton(i){
        var btn=E('button',{type:'button',class:'btn cbi-button-action',click:function(){
            if(btn.disabled||btn.hidden||latest.busy||updatePending)return;
            var gh=latest.github||{},digest=gh.digest;
            var note=['Установить '+gh.version+'? Сохраним копию настроек и сверим SHA-256. Может потребоваться повторный вход в LuCI.',
                latest.core_repair?'Установить доступную версию xray-core через apk? При отсутствии обновления будет запрошена переустановка. Служба может перезапуститься.':'Обновить ядро Xray из репозиториев OpenWrt? Служба перезапустится.',
                'Применить новые базы DAT? Служба может перезапуститься.'][i];
            var accept=E('button',{type:'button',class:'btn cbi-button-action',click:function(){
                if(accept.disabled)return;
                accept.disabled=true;closePanel();
                if(btn.hidden||btn.disabled||latest.busy||updatePending||(i===0&&digest!==(latest.github||{}).digest)){
                    notify({ok:false,message:'Состояние изменилось. Проверь доступность обновления ещё раз.'});return;
                }
                sendUpdate(installActions[i],digest);
            }},'Установить');
            openPanel('Обновление · '+components[i],[E('p',{},document.createTextNode(note)),
                E('div',{class:'right'},[E('button',{type:'button',class:'btn',click:closePanel},'Отмена'),document.createTextNode(' '),accept])]);
        }},'Установить обновление');
        return btn;
    }
    var installUpdate=installButton(0),coreInstall=installButton(1),datInstall=installButton(2);
    var checks=['manager-check','core-check','dat-check'].map(function(action){
        return E('button',{type:'button',class:'btn cbi-button',click:function(){sendUpdate(action);}},'Проверить');
    });
    function iconButton(btn,kind,label){
        btn.setAttribute('class','xs-icon xs-'+kind);
        btn.setAttribute('aria-label',label);btn.title=label;
        btn.replaceChildren(E('span',{'aria-hidden':'true'}));
        return btn;
    }
    var switcher=button('Переключить VLESS ключ','switch-link'),latest={};
    switcher.classList.add('cbi-button-action');
    var selectButtons={},metrics={},reloadAfter=false,wasBusy=false,afterAction=null;
    function openHealthSettings(){
        healthSettings().then(function(saved){
            var fields={},definitions=[['pause_minutes','Пауза после ручной смены, минут',30,1,1440],['active_interval','Активный узел, секунд',15,5,300],['reserve_interval','Резервные узлы, секунд',60,15,3600],['switch_cooldown','Пауза между сменами ради пинга, секунд',300,0,3600],['improvement_percent','Улучшение не менее, %',30,10,90],['improvement_ms','Улучшение не менее, мс',100,20,2000],['stable_rounds','Последовательных подтверждений',3,2,10]];
            var rows=definitions.map(function(d){var input=E('input',{type:'number',min:d[3],max:d[4],value:saved[d[0]]==null?d[2]:saved[d[0]],style:'width:110px'});fields[d[0]]=input;return E('label',{style:'display:flex;justify-content:space-between;gap:15px;margin:10px 0'},[d[1],input]);});
            rows.unshift(E('p',{},'При отказе активного узла резервные проверяются сразу. Ограничения смены ради меньшего пинга на аварийное переключение не действуют.'));
            rows.push(E('div',{style:'display:flex;gap:8px'},[E('button',{class:'btn',click:function(){closePanel();}},'Отмена'),E('button',{class:'btn cbi-button-positive',click:function(){var settings={};definitions.forEach(function(d){settings[d[0]]=Number(fields[d[0]].value);});result(setHealthSettings(JSON.stringify(settings)));closePanel();}},'Сохранить')]));
            openPanel('Проверки и переключение узлов',rows);
        });
    }
    var confirmation=E('section',{hidden:true});
    function ask(text,acceptLabel,cancelLabel){
        if(!confirmation.hidden)return Promise.resolve(false);
        return new Promise(function(resolve){
            function finish(ok){
                confirmation.hidden=true;confirmation.replaceChildren();body.hidden=false;nav.hidden=!activeTab;
                resolve(ok);
            }
            var cancel=E('button',{type:'button',class:'btn',click:function(){finish(false);}},cancelLabel||'Отмена');
            confirmation.replaceChildren(E('strong',{},'Подтверждение'),E('p',{},document.createTextNode(text)),
                E('div',{class:'xs-row'},[cancel,E('button',{type:'button',class:'btn cbi-button-action',click:function(){finish(true);}},acceptLabel||'Подтвердить')]));
            body.hidden=true;nav.hidden=true;confirmation.hidden=false;cancel.focus();
        });
    }
    function result(p,refreshData){return p.then(function(r){if(!r.ok)notify(r);if(r.ok){reloadAfter=refreshData;wasBusy=true;}else{afterAction=null;}return refresh();}).catch(function(e){notify({ok:false,message:String(e)});});}
    function button(label,action,confirmation){return E('button',{class:'btn cbi-button',click:async function(){if(latest.busy)return;if(!confirmation||await ask(confirmation)){afterAction=action;result(controlCall(action),action==='reset-settings');}}},label);}
    function setStatus(s){
        latest=s;statusOffline=false;
        switcher.hidden=!!s.subscription||!!s.manualJSON;
        var mixed=!!(s.subscription||s.manualJSON);
        routeHelp.textContent=mixed?'Сначала BLOCK и DIRECT роутера, затем конкретные правила профиля. PROXY использует маршрут профиля перед общим правилом.':'Порядок проверки — BLOCK → DIRECT → PROXY. Списки общего действия сохраняются и пропускаются.';
        routeFooter.textContent=mixed?'Выбор для несовпадений действует, если у профиля нет подходящего правила.':'Если все узлы недоступны, LAN работает напрямую.';
        if(profileDefault.hidden===!!s.subscription){
            profileDefault.hidden=!s.subscription;
            fallbackSelect.value=s.subscription&&!routeSaved.useLocalFallback?'profile':routeSaved.fallback||'direct';
        }
        if(updateCounts&&routeHelp.mixed!==mixed){routeHelp.mixed=mixed;updateCounts();}
        paintDates(s);
        var gh=s.github||{};
        githubText.textContent=(gh.message||'Проверка GitHub в 03:00 МСК');
        versions.textContent='Smart '+UI_VERSION+'   ·   '+((s.core||'Xray').split(' (')[0]);
        updateControls(s);
        coreInstall.title=s.core_repair?'Восстановить пакет Xray':'Установить обновление · Ядро Xray';
        coreInstall.setAttribute('aria-label',coreInstall.title);
        coreInfo.textContent=s.core_repair?'После отката требуется сверка с apk':s.core_offer?'Есть обновление':s.core_checked?'Обновлений нет':'Проверка в 03:00 МСК';
        datInfo.textContent=s.dat_phase || (s.dat_check==='available'?((s.nodes||[]).length?'Есть изменения':'Добавь ключ для установки'):s.dat_check==='current'?'Базы актуальны':'Автообновление в 03:00 МСК');
        overview(s);dnsLabel();
        Object.keys(selectButtons).forEach(function(k){
            var b=selectButtons[k],active=!s.subscription&&!s.manualJSON&&Number(k)===s.active_node&&s.running;
            b.disabled=!!s.busy||!s.enabled||!s.running||active;
            b.textContent=active?'Активный ключ':'Включить этот ключ';
            b.title=!s.running?'Сначала включи службу':'Проверить HTTPS и выбрать для общего прокси. Правила стран сохраняются.';
        });
        switcher.disabled=!!s.busy||!s.running||!s.enabled||!s.active_node||(s.nodes||[]).length<2;
        switcher.title=switcher.disabled?'Нужны активный ключ, резервный ключ и свободная служба':'Проверить резерв и временно исключить текущий ключ';
        var names={'manager-check':'Проверка Xray Smart завершена','core-check':'Проверка ядра завершена','dat-check':'Проверка DAT завершена','reset-settings':'Настройки сброшены','delete-link':'Ключ удалён','add-link':'Ключ добавлен','set-link':'Ключ заменён','set-routes':'Маршруты сохранены','set-exclusions':'Исключения сохранены','set-health-settings':'Параметры проверок сохранены','update-geo':'Базы DAT обновлены','enable':'Служба включена','disable':'Служба выключена','restart':'Служба перезапущена','repair':'Диагностика завершена'};
        job.textContent=s.busy?((s.job||'').startsWith('Обновление ·')?s.job:'Выполняется операция…'):names[(s.job||'').replace(/^Готово: /,'')]||s.job||'';
        notice.textContent=[s.nodes&&!s.nodes.length?'Нажми «+ Добавить» и вставь подписку, VLESS или JSON Xray.':'',s.lan==='held'?'Правила LAN ещё активны, но работа службы не подтверждена. Связь может прерываться.':s.lan==='partial'?'Не хватает правил перехвата LAN. Если предупреждение не исчезнет, запусти диагностику.':s.enabled&&!s.intercept?'LAN работает напрямую. Правила Xray сейчас не действуют.':'',s.routes_pending?'Часть правил ожидает DAT. Обнови базы для применения всех категорий.':''].filter(Boolean).join(' ');
        notice.className='xs-alert';
        if(!s.busy&&s.job==='Готово: manager-update')job.textContent='Обновление завершено';
        if(!s.busy&&(s.job||'')==='Готово: core-update')job.textContent=s.core_update_message||s.job;
        if(s.manager_version&&s.manager_version!==UI_VERSION)job.textContent+=' · Версия панели '+UI_VERSION+' отличается от менеджера '+s.manager_version+'. Обнови страницу без кэша.';
        if(!s.subscription&&!s.manualJSON&&activeTab===0)(s.nodes||[]).forEach(function(n){if(metrics[n.index])metrics[n.index].textContent=(n.index===s.active_node?'Активен · ':'')+(n.pause?'Пауза ещё '+Math.ceil(n.pause/60)+' мин':'HTTPS · '+n.delay);});
        if(wasBusy&&!s.busy){
            var done=afterAction;afterAction=null;
            if((done==='sub-apply'||done==='sub-vless'||done==='sub-json')&&(s.job||'').startsWith('Готово:'))clearNewKey();
            if(done&&done.indexOf('sub-')===0){
                subLoad(done==='sub-list',done).then(function(){
                    if(done!=='sub-list'){
                        if((s.job||'').startsWith('Готово:')){subURL.value='';sourceURL='';}
                        loadManualLinks().then(function(v){renderLinks(v.links||[],v.revision);setStatus(latest);});
                    }
                });
            }
            if(done==='diagnose'){if((s.job||'').indexOf('Готово:')===0)showReport();else{reportPending=false;reportHandle=null;}}

            if((done==='import-backup'||done==='reset-settings'||done==='manager-update')&&(s.job||'').indexOf('Готово:')===0){window.location.reload();return;}

            if(reloadAfter){
                var what=reloadAfter;reloadAfter=false;
                if((s.job||'').indexOf('Ошибка:')!==0){
                    if(what==='dns'){net=pendingDNS;dnsLabel();}
                    if(what==='routes')routesCall().then(renderRoutes);
                    else if(what==='links')loadManualLinks().then(function(v){renderLinks(v.links||[],v.revision);setStatus(latest);});
                }
            }
            if(deviceDirty){deviceDirty=false;if((s.job||'').startsWith('Готово:'))renderDevices();}
        }
        wasBusy=!!s.busy;
    }
    var statusRequest=0;
    function refresh(){
        if(document.hidden&&!wasBusy)return Promise.resolve();
        var request=++statusRequest;
        return statusCall(activeTab===0?1:0).then(function(s){
            if(request!==statusRequest)return;
            if(typeof s.running!=='boolean')throw Error('Нет данных LuCI');
            setStatus(s);
        }).catch(function(e){if(request!==statusRequest)return;switcher.disabled=true;statusOffline=true;updateControls(latest);power.disabled=restart.disabled=true;hero.setAttribute('data-on','false');heading.textContent='Нет связи';clockStart=0;job.textContent='Не удалось прочитать состояние: '+e;});}
    function connectionName(raw,fallback){
        var name=String(raw||'');
        if(/^base64:/i.test(name)){
            try{
                var bytes=atob(name.slice(7).replace(/-/g,'+').replace(/_/g,'/'));
                name=decodeURIComponent(Array.from(bytes,function(c){
                    return '%'+c.charCodeAt(0).toString(16).padStart(2,'0');
                }).join(''));
            }catch(e){}
        }
        for(var pass=0;pass<2&&/%[0-9a-f]{2}/i.test(name);pass++){
            name=name.replace(/(?:%[0-9a-f]{2})+/gi,function(run){
                try{return decodeURIComponent(run);}catch(e){
                    try{
                        var data=Uint8Array.from(run.match(/[0-9a-f]{2}/gi),function(b){return parseInt(b,16);});
                        return new TextDecoder('windows-1251',{fatal:true}).decode(data);
                    }catch(err){return run;}
                }
            });
        }
        name=name.replace(/[\u0000-\u001f\u007f\ufffd]+/g,' ').trim();
        return name||fallback;
    }
    function label(v){
        var pos=v.indexOf('#');
        return connectionName(pos<0?'':v.slice(pos+1),'без примечания');
    }
    function renameKey(index,link){
        var field=E('input',{type:'text',maxlength:80,style:'width:100%',value:link.includes('#')?label(link):''});
        openPanel('Название ключа №'+index,[field,E('div',{class:'xs-row'},[
            E('button',{class:'btn cbi-button-action',click:function(){
                var name=field.value.trim();
                var updated=link.split('#')[0]+(name?'#'+encodeURIComponent(name):'');
                if(updated.length>2048){notify({ok:false,message:'Сократи название ключа.'});return;}
                closePanel();
                result(setLink(index,updated),'links');
            }},'Сохранить название'),
            E('button',{class:'btn',click:closePanel},'Отмена')
        ])]);
    }
    function loadManualLinks(){
        if(sourceMode!=='manual')return Promise.resolve({links:[]});
        return linksCall().then(function(v){hasManual=!!(v.links||[]).length;return v;});
    }
    function renderLinks(values,revision){
        if(!subActive&&!jsonActive&&sourceMode==='manual')nodeNames=values.map(function(v,i){return label(v)==='без примечания'?'Ключ № '+(i+1):label(v);});
        links.replaceChildren();metrics={};selectButtons={};
        if(!values.length&&!jsonKeys.length)links.appendChild(E('p',{},'Добавь первый ручной ключ.'));
        var parked=subActive||jsonActive;
        if(jsonActive)manualSub.disabled=!values.length;
        if(!values.length&&jsonKeys.length&&subActive)manualSub.title='Включится первый сохранённый ключ.';
        else manualSub.title='';
        values.forEach(function(v,i){
            var input=E('textarea',{rows:2,autocomplete:'off',spellcheck:'false',hidden:true,style:'width:100%;margin:8px 0'});
            var reveal=E('button',{class:'btn',click:function(){
                if(input.hidden){input.hidden=false;input.value=v;reveal.textContent='Скрыть и отменить правки';}
                else{input.hidden=true;input.value='';reveal.textContent='Показать ключ';}
                replace.hidden=input.hidden;
            }},'Показать ключ');
            var replace=E('button',{class:'btn cbi-button-action',hidden:true,click:function(){result(setLink(i+1,input.value),'links');}},'Заменить');
            selectButtons[i+1]=E('button',{class:'btn cbi-button-action',style:'margin:0 8px 6px 0',click:async function(){
                if(selectButtons[i+1].disabled)return;
                if(!input.hidden&&input.value!==v){notify({ok:false,message:'Сначала сохрани изменение ключа.'});return;}
                if(parked){sendJSON({action:'sub-manual',target:i+1});return;}
                var node=(latest.nodes||[]).find(function(n){return n.index===i+1;});
                if(node&&node.pause&&!await ask('Проверить ключ №'+(i+1)+' и снять паузу после успешного переключения?'))return;
                selectButtons[i+1].disabled=true;afterAction='select-link';result(selectLink(i+1));
            }},'Включить этот ключ');
            metrics[i+1]=E('div',{},parked?'Сохранён':'Ожидаю проверку…');
            var remove=E('button',{class:'btn cbi-button-negative',click:async function(){if(latest.busy||remove.disabled||!await ask('Удалить ключ '+(i+1)+'?'))return;
                remove.disabled=true;
                result(deleteLink(i+1,revision),'links').finally(function(){remove.disabled=false;});}},'Удалить');
            remove.disabled=!parked&&values.length<=1;
            remove.title=remove.disabled?'Нужен хотя бы один ключ':'';
            links.appendChild(E('div',{class:'xs-key'},[
                E('div',{class:'xs-line'},[E('strong',{},document.createTextNode(label(v)==='без примечания'?'Ключ № '+(i+1):label(v))),selectButtons[i+1]]),
                metrics[i+1],E('details',{},[E('summary',{},'Изменить VLESS'),reveal,input,
                E('button',{class:'btn',click:function(){renameKey(i+1,v);}},'Переименовать'),
                replace,remove])
            ]));
        });
        jsonKeys.forEach(function(item,i){
            var active=jsonActive&&item.name===activeJSONName;
            links.appendChild(E('div',{class:'xs-key'},[
                E('strong',{},'Ключ '+(values.length+i+1)+' · JSON'),
                E('span',{style:'margin-left:10px'},document.createTextNode(item.name)),
                E('button',{class:'btn',click:function(){renameJSON(item);}},'Переименовать'),
                E('div',{},'Узлов VLESS · '+item.count),
                E('button',{class:'btn cbi-button-action',disabled:active,click:function(){sendJSON({action:'sub-json-use',name:item.name});}},active?'Активный ключ':'Включить этот ключ'),
                E('button',{class:'btn cbi-button-negative',disabled:active,click:async function(){if(await ask('Удалить ключ «'+item.name+'»?'))sendJSON({action:'sub-json-delete',name:item.name});}},'Удалить')
            ]));
        });
    }
    var manualContainer=E('div',{},[links]);
    var subRead=call('subscription'),subSend=call('subscriptionAction',['data']);
    var subPane=E('section'),subURL=E('input',{type:'url',autocomplete:'off',autocapitalize:'off',autocorrect:'off','data-lpignore':'true','data-1p-ignore':'true','data-bwignore':'true',spellcheck:false,placeholder:'https://…',style:'flex:1 1 240px'}),
        subSelect=E('select',{style:'width:100%'}),subMessage=E('p'),subActions=E('div'),subChoice=E('div'),hasManual=false,subActive=false,linked=false,sourceURL='';
    async function subRun(action){
        if(latest.busy)return;
        var payload={action:action,connect:action==='sub-apply'};
        if(action==='sub-list'||action==='sub-apply'||action==='sub-import'){
            payload.url=subURL.value.trim();
            payload.userAgent=agentInput.value.trim();
            if(!/^[ -~]{0,256}$/.test(payload.userAgent)){
                notify({ok:false,message:'User-Agent должен содержать до 256 печатных символов ASCII.'});
                return;
            }
            if(extracting){
                if(!/^https:\/\//i.test(payload.url)){notify({ok:false,message:'Введи ссылку HTTPS.'});return;}
                payload.extract=true;
            }else{
                var device={};
                Object.keys(deviceInputs).forEach(function(k){device[k]=deviceInputs[k].value.trim();});
                payload.useSavedDevice=!!(savedDevice&&savedDevice.hasID&&!payload.url&&!deviceInputs.id.edited);
                if(payload.useSavedDevice)device.id='';
                var parts=/^(.+?)\s+((?:[a-zA-Z][a-zA-Z_-]*[_-])?[0-9]\S*)$/.exec(device.platform);
                device.os=parts?parts[1]:device.platform;
                device.version=parts?parts[2]:'';
                delete device.platform;
                if((/\{os(?:_lower)?\}/.test(payload.userAgent)&&!device.os)||
                    (payload.userAgent.includes('{hwid}')&&!device.id&&!payload.useSavedDevice)){
                    notify({ok:false,message:'Для шаблона User-Agent заполни соответствующие поля платформы и HWID.'});
                    return;
                }
                if(device.id&&!/^[A-Za-z0-9=-]{10,64}$/.test(device.id)){
                    notify({ok:false,message:'HWID от 10 до 64 символов. Допустимы латинские буквы, цифры, дефис и знак равенства.'});
                    return;
                }
                if([device.os,device.version,device.model].some(function(v){return /[^ -~]|["\\]/.test(v);})){
                    notify({ok:false,message:'Для модели и ОС используй печатные символы ASCII без двойных кавычек и обратной косой черты.'});
                    return;
                }
                payload.device=device;
            }
            if(!(linked&&!payload.url)&&!/^https:\/\//i.test(payload.url)){notify({ok:false,message:'Введи ссылку HTTPS.'});return;}
            if(action==='sub-list'){sourceURL=payload.url;subChoice.hidden=true;}
            else{
                if(sourceURL!==payload.url||!subSelect.value){notify({ok:false,message:'Загрузите список заново и выберите подключение.'});return;}
                var chosen=subSelect.options&&subSelect.options[subSelect.selectedIndex];
                if(chosen&&chosen.problem){describeChoice();return;}
                if(extracting&&chosen&&chosen.skipped&&!await ask('Несовместимых узлов '+chosen.skipped+'. Продолжить только с доступными VLESS?'))return;
                if(!extracting&&chosen&&chosen.entries.length){
                    if(!lanEntry.value){notify({ok:false,message:'Выбери вход профиля для LAN.'});return;}
                    payload.lanEntry=lanEntry.value;
                }
                payload.name=subSelect.value;

                if(action==='sub-import'&&(subActive||jsonActive?hasManual:(latest.nodes||[]).length)&&!await ask('Заменить ручной список всеми ключами выбранного подключения?'))return;

            }
        }
        if(action==='sub-manual'&&!hasManual&&jsonKeys.length){
            if(!jsonActive)sendJSON({action:'sub-json-use',name:jsonKeys[0].name});
            return;
        }
        if(action==='sub-manual'&&!hasManual&&!await ask('Ручной список пуст. Скопировать в него текущие узлы без правил профиля?'))return;
        if(action==='sub-forget'&&!await ask('Удалить сохранённую подписку?'))return;
        afterAction=action;subMessage.textContent='Выполняется…';result(subSend(JSON.stringify(payload)));
    }
    function subBtn(text,action){return E('button',{class:'btn',click:function(){subRun(action);}},text);}
    var refreshSub=subBtn('Обновить сейчас','sub-refresh'),manualSub=subBtn('Включить ручной режим','sub-manual'),
        useSub=subBtn('Включить подписку','sub-use'),forgetSub=subBtn('Удалить подписку','sub-forget');
    var sourceMode='',extracting=false,hasSaved=false,jsonActive=false,savedChoices=[],savedName='',savedEntry='';
    var jsonKeys=[],activeJSONName='';
    var jsonBox=E('div',{class:'xs-key',hidden:true}),jsonText=E('textarea',{rows:2,placeholder:'HTTPS-подписка, vless://… или JSON Xray',autocomplete:'off',spellcheck:false,style:'width:100%;font-family:monospace'});
    var jsonName=E('input',{type:'text',placeholder:'Название (необязательно)',maxlength:96,autocomplete:'off'}),jsonEntry=E('select',{hidden:true});
    function sendJSON(data){
        if(latest.busy)return;
        var body=JSON.stringify(data);
        if(new Blob([body]).size>60000){notify({ok:false,message:'Профиль больше 60 000 байт. Вставь один профиль.'});return;}
        afterAction=data.action;subMessage.textContent='Выполняется…';result(subSend(body));
    }
    function parseJSONKey(){
        var obj=JSON.parse(jsonText.value.trim());
        if(Array.isArray(obj)&&obj.length===1)obj=obj[0];
        if(!obj||!Array.isArray(obj.outbounds))throw Error();
        return obj;
    }
    jsonText.addEventListener('input',function(){
        var raw=jsonText.value.trim(),url=/^https:\/\//i.test(raw);
        if(url&&sourceMode!=='subscription')showSource('subscription');
        jsonBox.hidden=false;connectRow.hidden=url;sourceForm.hidden=!url;
        subURL.hidden=true;subURL.value=url?raw:'';
        invalidateChoice();updateDeviceFields();mountInputs();
        if(!agentEdited)agentInput.value='';
        addSource.textContent='Отмена';
        jsonEntry.hidden=true;jsonEntry.value='';
        if(url)return;
        try{
            var obj=parseJSONKey(), tags=[];
            (obj.routing&&obj.routing.rules||[]).forEach(function(rule){
                [].concat(rule.inboundTag||[]).forEach(function(tag){if(typeof tag==='string'&&tags.indexOf(tag)<0)tags.push(tag);});
            });
            jsonEntry.replaceChildren(E('option',{value:''},'Вход LAN · автоматически'));
            tags.forEach(function(tag){jsonEntry.appendChild(E('option',{value:tag},document.createTextNode(tag)));});
            jsonEntry.hidden=tags.length<2;
        }catch(e){}
    });
    function renameJSON(item){
        var field=E('input',{type:'text',maxlength:96,style:'width:100%',value:item.name});
        openPanel('Название ключа',[field,E('div',{class:'xs-row'},[
            E('button',{class:'btn cbi-button-action',click:function(){
                var name=field.value.trim();
                if(!name||name===item.name)return;
                closePanel();sendJSON({action:'sub-json-rename',name:item.name,newName:name});
            }},'Сохранить название'),
            E('button',{class:'btn',click:closePanel},'Отмена')
        ])]);
    }
    function clearNewKey(){
        jsonText.value='';jsonName.value='';jsonEntry.hidden=true;jsonEntry.value='';
    }
    function addManualKey(){
        if(latest.busy)return;
        var raw=jsonText.value.trim(),name=jsonName.value.trim();
        if(raw.startsWith('vless://')){
            var value=name?raw.split('#')[0]+'#'+encodeURIComponent(name):raw;
            if(value.length>2048||/[\r\n]/.test(value)){notify({ok:false,message:'Вставь одну VLESS-ссылку до 2048 символов.'});return;}
            sendJSON({action:'sub-vless',link:value,connect:true});return;
        }
        var obj;
        try{obj=parseJSONKey();}catch(e){notify({ok:false,message:'Вставь ссылку VLESS или один JSON Xray с массивом outbounds.'});return;}
        if(!name){
            var base=String(obj.remarks||obj.name||'JSON').trim().slice(0,86)||'JSON';
            name=base;
            for(var i=2;jsonKeys.some(function(k){return k.name===name;});i++)name=base+' '+i;
        }
        sendJSON({action:'sub-json',name:name,profile:obj,saveOnly:false,connect:true,lanEntry:jsonEntry.value||''});
    }
    var connectRow=E('div',{class:'xs-row'},[jsonName,jsonEntry,E('button',{class:'btn cbi-button-action',click:addManualKey},'Подключить')]);
    jsonBox.append(jsonText,connectRow);
    var sourceContainer=E('div'),sourceTabs=E('div',{class:'xs-row'}),sourceForm=E('div',{class:'xs-key',role:'group'});
    var manualTab=E('button',{class:'btn',click:function(){if(!latest.busy){
        showSource('manual');
        loadManualLinks().then(function(v){renderLinks(v.links||[],v.revision);setStatus(latest);}).catch(function(){notify({ok:false,message:'Не удалось загрузить ручные ключи.'});});
    }}},'Ручные ключи');
    var subscriptionTab=E('button',{class:'btn',click:function(){if(!latest.busy)showSource('subscription');}},'Подписка');
    var extract=E('button',{class:'btn',click:function(){showSource('manual',true);}},'Извлечь из подписки');
    var applySub=subBtn('Применить профиль','sub-apply'),importSub=subBtn('Импортировать ключи','sub-import');
    var savedAgent='',agentEdited=false;
    var agentInput=E('input',{type:'text',maxlength:256,autocomplete:'off',autocapitalize:'off',autocorrect:'off','data-lpignore':'true','data-1p-ignore':'true','data-bwignore':'true',spellcheck:false,
        placeholder:'Happ/1.1.1/ios/1234567890123',style:'flex:1 1 220px;min-width:0'});
    agentInput.addEventListener('input',function(){
        agentEdited=true;
        invalidateChoice();
    });
    var agentRow=E('div',{class:'xs-row'},[
        E('label',{class:'xs-row',style:'flex:1 1 300px'},['User-Agent',agentInput]),
        E('button',{class:'btn',type:'button',click:function(){
            agentInput.value='';
            agentEdited=true;
            invalidateChoice();
        }},'Очистить')
    ]);
    var savedDevice=null;
    var deviceInputs={},deviceFields=E('div',{class:'xs-device',style:'margin:12px 0'});
    function deviceInput(key,title,hint){
        var field=E('input',{type:'text',autocomplete:'off',spellcheck:false,
            maxlength:key==='id'?64:80,placeholder:hint,style:'width:100%;box-sizing:border-box'});
        deviceInputs[key]=field;
        field.addEventListener('input',function(){field.edited=true;invalidateChoice();});
        deviceFields.appendChild(E('label',{},[title,field]));
    }
    deviceInput('model','Модель','Необязательно');
    deviceInput('platform','Платформа','Например, iOS 26.6.1');
    deviceInput('id','HWID','Только если требует провайдер');
    function invalidateChoice(){
        subChoice.hidden=true;
        sourceURL='';
    }
    function updateDeviceFields(){
        var reuse=savedDevice&&!subURL.value.trim();
        deviceInputs.id.placeholder='Только если требует провайдер';
        ['platform','model','id'].forEach(function(k){
            if(!deviceInputs[k].edited)deviceInputs[k].value=reuse?savedDevice[k]:'';
        });
    }
    
    function showSource(mode,oneTime,keep){
        if(!keep){
            subURL.value='';sourceURL='';subChoice.hidden=true;
            agentEdited=false;
            agentInput.value=oneTime?'':savedAgent;
            Object.keys(deviceInputs).forEach(function(k){deviceInputs[k].value='';deviceInputs[k].edited=false;});
            updateDeviceFields();
        }
        if(sourceMode!==mode)sourceScroll.scrollTop=0;
        sourceMode=mode;
        extracting=!!oneTime;
        var manual=mode==='manual';
        manualTab.setAttribute('aria-pressed',String(manual));
        subscriptionTab.setAttribute('aria-pressed',String(!manual));
        links.hidden=!manual||extracting;
        jsonBox.hidden=true;subURL.hidden=false;
        if(!manual&&!keep&&linked&&savedChoices.length)fillChoices(savedChoices,true);
        addSource.textContent=extracting?'Отмена':'+ Добавить';

        extract.hidden=!manual||extracting;
        manualSub.hidden=!manual;
        manualSub.disabled=!subActive&&(!jsonActive||!hasManual);
        manualSub.textContent=subActive?'Включить ручной режим':jsonActive?'Включить список VLESS':'Ручной режим включён';
        sourceForm.hidden=!extracting&&!keep;
        if(!sourceForm.hidden)addSource.textContent='Отмена';
        editSubscription.hidden=manual||!linked;
        mountInputs();
        refreshSub.hidden=manual||!subActive||!linked;
        useSub.hidden=manual||subActive||!hasSaved;
        forgetSub.hidden=manual||(!subActive&&!hasSaved);
        deviceFields.hidden=extracting;
        more.hidden=!manual;switcher.hidden=!manual||!!latest.subscription||!!latest.manualJSON;
        sourceHead.hidden=manual;manualSub.hidden=!manual||(!subActive&&!jsonActive);
        profileList();
        subURL.placeholder=extracting||!linked?'https://…':'Оставь пустым для текущей подписки';
        applySub.hidden=extracting;
        importSub.hidden=!extracting;
    }
    sourceTabs.append(subscriptionTab,manualTab);
    subActions.append(manualSub,useSub,extract,switcher);
    subChoice.hidden=true;
    subURL.addEventListener('input',function(){
        invalidateChoice();
        if(!agentEdited)agentInput.value=extracting||subURL.value.trim()?'':savedAgent;
        updateDeviceFields();
    });
    var lanEntry=E('select',{style:'width:100%'});
    var entryRow=E('label',{hidden:true,style:'width:100%'},['Вход профиля для LAN',lanEntry]);
    var choiceNote=E('small',{style:'white-space:normal'});
    function describeChoice(){
        var opt=subSelect.options&&subSelect.options[subSelect.selectedIndex];
        var reason=opt&&opt.problem;
        var entries=(!reason&&!extracting&&opt&&opt.entries)||[];
        entryRow.hidden=!entries.length;
        lanEntry.replaceChildren(E('option',{value:''},'Выбери вход для трафика LAN'));
        entries.forEach(function(tag){
            lanEntry.appendChild(E('option',{value:tag},document.createTextNode(tag)));
        });
        if(entries.length){
            lanEntry.value=entries.indexOf(opt.savedEntry)>=0?opt.savedEntry:'';
            reason='У входов разные маршруты. Будут действовать общие правила и правила выбранного входа.';
        }
        choiceNote.textContent=reason||'';
        choiceNote.hidden=!reason;
        applySub.disabled=!!(opt&&opt.problem)||(!entryRow.hidden&&!lanEntry.value);
        importSub.disabled=!!(opt&&opt.problem);
    }
    subSelect.addEventListener('change',describeChoice);
    lanEntry.addEventListener('change',function(){applySub.disabled=!lanEntry.value;});
    subChoice.append(subSelect,entryRow,applySub,importSub,choiceNote);
    sourceForm.append(deviceFields,agentRow,E('div',{class:'xs-row'},[subURL,subBtn('Загрузить подключения','sub-list')]),subChoice);
    var profileRows=E('div',{class:'xs-profiles'}),profileHeader=E('strong'),sourceTools=E('div',{class:'xs-line'});
    var editSubscription=E('button',{class:'btn',click:function(){
        showSource('subscription');sourceForm.hidden=false;mountInputs();subURL.focus();addSource.textContent='Отмена';
    }},'Параметры подписки');
    var addSource=E('button',{class:'xs-add',click:function(){
        sourceScroll.scrollTop=0;
        var cancel=extracting||!jsonBox.hidden||!sourceForm.hidden;
        showSource(sourceMode||'manual');clearNewKey();
        if(cancel)return;
        jsonBox.hidden=false;connectRow.hidden=false;addSource.textContent='Отмена';jsonText.focus();
    }},'+ Добавить');
    var more=E('button',{class:'xs-more',title:'Проверки и переключение узлов','aria-label':'Проверки и переключение узлов',click:openHealthSettings},'•••');
    sourceTools.append(sourceTabs,addSource,more);
    var sourceHead=E('div',{class:'xs-line xs-source-head'},[profileHeader,refreshSub]);
    subPane.setAttribute('class','xs-source');
    var sourceScroll=E('div',{class:'xs-source-scroll'},[jsonBox,sourceContainer,sourceHead,subActions,profileRows,manualContainer,subMessage]);
    subPane.append(sourceTools,sourceScroll);
    function profileList(){
        profileRows.replaceChildren();
        profileRows.hidden=sourceMode==='manual';
        if(profileRows.hidden)return;
        var choices=savedChoices.filter(function(x){return !x.group;});
        profileHeader.textContent='Моя подписка'+(choices.length?'  ·  '+choices.length:'');
        if(!choices.length&&subActive)profileRows.appendChild(E('strong',{},document.createTextNode(connectionName(savedName,'Сохранённый профиль'))));
        choices.forEach(function(x){
            var active=subActive&&savedName===x.name;
            var text=connectionName(x.name,'Профиль'),match=text.match(/^[\u{1F1E6}-\u{1F1FF}]{2}/u);
            var icon=match?match[0]:'✧';
            if(match&&text.slice(icon.length).trim())text=text.slice(icon.length).trim();
            var pick=E('button',{class:'xs-profile','aria-pressed':String(active),click:async function(){
                if(latest.busy)return;
                if(!linked){notify({ok:false,message:'Для переключения добавь ссылку подписки.'});return;}
                if(subURL.value.trim()||agentEdited||Object.keys(deviceInputs).some(function(k){return deviceInputs[k].edited;})){
                    if(!await ask('Отменить правки и выбрать профиль сохранённой подписки?'))return;
                }
                showSource('subscription');
                subSelect.value=x.name;describeChoice();
                if(x.issue||x.complex||(x.entries||[]).length||x.skipped||!subSelect.value){
                    sourceForm.hidden=false;addSource.textContent='Скрыть форму';mountInputs();subChoice.scrollIntoView({block:'nearest'});return;
                }
                if(!active||!latest.enabled)subRun('sub-apply');
            }},[E('span',{class:'xs-symbol'},document.createTextNode(icon)),E('strong',{},document.createTextNode(text)),
                E('small',{},x.issue||x.complex?'Подробнее':(x.count||0)+' VLESS'),E('span',{},active?'✓':'○')]);
            profileRows.appendChild(pick);
        });
    }
    subActions.append(editSubscription,forgetSub);
    function fillChoices(choices,reuse){
        subSelect.replaceChildren(E('option',{value:''},'Выбери подключение'));
        choices.forEach(function(x,i){
            if(x.group&&!extracting)return;
            var name=connectionName(x.name,'Подключение №'+(i+1));
            var detail=x.issue||x.count+' VLESS'+(extracting?'':x.complex?' · '+(x.reason||'доступно только извлечение'):' · правил '+x.rules);
            if(x.directReserve&&!extracting)detail+=' · резерв напрямую по правилам подписки';
            if(x.guarded&&!extracting)detail+=' · нет резервного выхода, при отказе блокировка';
            if(x.skipped&&!x.issue)detail+=' · пропущено '+x.skipped;
            var opt=E('option',{value:x.name},document.createTextNode(name+' · '+detail));
            opt.entries=Array.isArray(x.entries)?x.entries:[];
            opt.savedEntry=reuse&&savedName===x.name?savedEntry:'';
            opt.skipped=x.skipped||0;
            opt.problem=x.issue||(!extracting&&x.complex?(x.reason||'Неподдерживаемые правила')+'. Можно извлечь совместимые узлы в разделе Ручные ключи.':'');
            subSelect.appendChild(opt);
        });
        if(reuse)subSelect.value=savedName;
        describeChoice();
        subChoice.hidden=!choices.length;
    }
    function subLoad(showList,action){
        return subRead().then(function(v){
            jsonActive=!!v.manualJSON;savedChoices=v.choices||[];savedName=v.name||'';savedEntry=v.lanEntry||'';
            jsonKeys=v.library||[];activeJSONName=v.jsonName||'';
            subActive=!!v.active;linked=!!v.linked;hasManual=!!v.manual;
            subURL.placeholder=linked?'Оставь пустым для текущей подписки':'https://…';
            var currentName=connectionName(v.name,'Сохранённый профиль');
            subMessage.textContent=v.message||'';
            hasSaved=!!v.saved;
            savedAgent=v.userAgent||'';
            savedDevice=v.customDevice?{id:v.deviceID||'',hasID:!!v.hwid,model:v.deviceModel||'',platform:[v.deviceOS,v.deviceVersion].filter(Boolean).join(' ')}:null;
            useSub.textContent='Включить подписку · '+currentName;
            var resetView=!sourceMode||(!showList&&(latest.job||'').startsWith('Готово:'));
            var keepManual=action==='sub-vless'||action==='sub-import'||(action&&action.indexOf('sub-json')===0);
            showSource(resetView?(subActive&&!keepManual?'subscription':'manual'):sourceMode,!resetView&&extracting,!resetView);
            overview(latest);
            if(showList&&!(latest.job||'').startsWith('Ошибка:')){
                fillChoices(v.options||[],!extracting&&!subURL.value.trim());
            }
        });
    }
    var fallbackSelect=E('select',{},[E('option',{value:'direct'},'Direct — напрямую'),E('option',{value:'proxy'},'Proxy — через VPN'),E('option',{value:'block'},'Block — блокировать')]);
    var routeSaved={},profileDefault=E('option',{value:'profile',hidden:true},'Как в подписке');
    fallbackSelect.appendChild(profileDefault);
    var routeHelp=E('p'),routeFooter=E('small'),updateCounts;
    var collect;
    function renderRoutes(info){
        var saved=info.routes||{}, kinds={geosite:'GeoSite',geoip:'GeoIP',domains:'Домены',ips:'IPv4 / CIDR'};
        var titles={proxy:'PROXY',direct:'DIRECT',block:'BLOCK'},owners={},cards={},active='geosite',duplicates=0;
        var bar=E('div',{class:'xs-row'}),board=E('div',{class:'xs-board'}),warning=E('small'),buttons={};
        routeSaved=saved;fallbackSelect.value=!profileDefault.hidden&&!saved.useLocalFallback?'profile':saved.fallback||'direct';
        function canonical(k,v){
            v=v.trim().toLowerCase();
            if(k==='domains'&&v&&!/^(domain:|full:)/.test(v))return 'domain:'+v.replace(/^\*\./,'');
            return v;
        }
        Object.keys(kinds).forEach(function(k){
            var map=owners[k]=new Map();
            ['block','direct','proxy'].forEach(function(a){
                ((saved[a]||{})[k]||[]).forEach(function(v){
                    v=canonical(k,v);
                    if(map.has(v)){duplicates++;return;}
                    if(v)map.set(v,a);
                });
            });
            buttons[k]=E('button',{class:'btn',type:'button',click:function(){active=k;refreshBoard();}},kinds[k]);
            bar.appendChild(buttons[k]);
        });
        if(duplicates)warning.textContent='Повторы из старых правил объединены по приоритету BLOCK → DIRECT → PROXY. Проверь перед сохранением.';
        function values(a,k){return Array.from(owners[k].keys()).filter(function(v){return owners[k].get(v)===a;});}
        function limit(k){return k==='geosite'||k==='geoip'?40:256;}
        function assign(a,k,items){
            var m=owners[k],fresh=Array.from(new Set(items.map(function(x){return canonical(k,x);}))).filter(function(x){return x&&x[0]!=='#'&&!m.has(x);});
            if(!fresh.length){notify({ok:false,message:'Пустой список или все значения уже назначены.'});return false;}
            if(values(a,k).length+fresh.length>limit(k)||((k==='geosite'||k==='geoip')&&m.size+fresh.length>100)){
                notify({ok:false,message:'Превышен лимит правил. До 40 категорий на блок и 100 каждого вида суммарно. Для адресов лимит 256 на блок.'});return false;
            }
            fresh.forEach(function(v){m.set(v,a);});refreshBoard();return true;
        }
        function picker(a){
            var k=active,geo=k==='geosite'||k==='geoip',m=owners[k],chosen=new Set();
            var field=geo?E('input',{placeholder:'Поиск среди свободных категорий',style:'width:100%'}):E('textarea',{rows:6,style:'width:100%',placeholder:k==='domains'?'example.org\nfull:only.example.org':'203.0.113.0/24'});
            var list=E('div',{class:'xs-choices',style:'max-height:42vh;display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,180px),1fr));gap:7px;overflow:auto;margin:12px 0'}),caption=E('p');
            var pool=Array.from(new Set((info[k]||[]).map(function(v){return canonical(k,v);}))).filter(function(v){return !m.has(v);}).sort();
            function update(){caption.textContent=geo?'Свободно '+pool.length+' · Отмечено '+chosen.size+' · В блоке '+values(a,k).length+' из 40':'По одному значению в строке. Занятые значения будут пропущены.';}
            function search(){
                var q=field.value.trim().toLowerCase();list.replaceChildren();
                pool.forEach(function(v){
                    if(!v.includes(q))return;
                    var check=E('input',{type:'checkbox',change:function(){if(check.checked)chosen.add(v);else chosen.delete(v);update();}});
                    check.checked=chosen.has(v);
                    list.appendChild(E('label',{style:'overflow-wrap:anywhere;white-space:normal'},[check,document.createTextNode(' '+v)]));
                });
                if(!list.childElementCount)list.textContent=(info[k]||[]).length?'Нет свободных совпадений':'Обнови DAT для загрузки каталога.';
            }
            update();if(geo){field.addEventListener('input',search);search();}
            openPanel(titles[a]+' · '+kinds[k],[caption,field,list,E('button',{class:'btn cbi-button-action',click:function(){
                if(assign(a,k,geo?Array.from(chosen):field.value.split(/\r?\n/)))closePanel();
            }},'Добавить'),E('button',{class:'btn',click:function(){closePanel();}},'Отмена')]);
        }
        Object.keys(titles).forEach(function(a){
            var count=E('small'),items=E('div',{class:'xs-tags'});
            cards[a]={count:count,items:items};
            board.appendChild(E('section',{class:'xs-lane xs-'+a},[
                E('div',{class:'xs-line'},[E('strong',{},titles[a]),E('button',{class:'btn',click:function(){picker(a);}},'+ Добавить')]),count,items
            ]));
        });
        function refreshBoard(){
            Object.keys(kinds).forEach(function(k){
                buttons[k].textContent=kinds[k]+' · '+owners[k].size;
                buttons[k].setAttribute('aria-pressed',String(k===active));
            });
            Object.keys(cards).forEach(function(a){
                var c=cards[a],k=active,arr=values(a,k);
                c.items.replaceChildren();c.count.textContent=kinds[k]+' · '+arr.length+' / '+limit(k)+(a===fallbackSelect.value&&!latest.manualJSON&&!latest.subscription?' · по умолчанию, правила пропускаются':'');
                if(!arr.length)c.items.appendChild(E('small',{},'Пока пусто'));
                arr.forEach(function(v){
                    var tag=E('button',{type:'button',class:'xs-tag',title:'Освободить '+v,click:function(){
                        owners[k].delete(v);refreshBoard();
                    }},[document.createTextNode(v),E('span',{},' ×')]);
                    c.items.appendChild(tag);
                });
            });
        }
        collect=function(){
            var out={version:1,fallback:fallbackSelect.value==='profile'?saved.fallback||'direct':fallbackSelect.value,skipFallback:true,useLocalFallback:latest.subscription?fallbackSelect.value!=='profile':!!saved.useLocalFallback};
            Object.keys(titles).forEach(function(a){out[a]={};Object.keys(kinds).forEach(function(k){out[a][k]=values(a,k);});});
            return out;
        };
        fallbackSelect.onchange=refreshBoard;
        if(!saved.skipFallback && saved.fallback && saved.fallback!=='proxy' && Object.keys(kinds).some(function(k){return values(saved.fallback,k).length;})){
            warning.textContent+=' До сохранения действуют прежние приоритеты. После сохранения совпадения в других блоках получат приоритет над общим действием.';
        }
        updateCounts=refreshBoard;
        refreshBoard();routeGrid.replaceChildren(bar,board,warning);
    }
    var save=E('button',{class:'btn cbi-button-action',style:'margin:12px 0',click:function(){
        try{result(saveRoutes(JSON.stringify(collect())),'routes');}catch(e){notify({ok:false,message:e.message});}
    }},'Сохранить маршруты');
    var upload=E('input',{type:'file',accept:'.json,application/json',style:'display:none',change:async function(){
        var f=upload.files&&upload.files[0];if(!f)return;
        if(!await ask('Используй только свою копию. Заменить настройки, ключи и подписку и восстановить состояние службы? Недостающие DAT загрузятся из сети. Сначала сохрани текущие настройки.')){upload.value='';return;}
        if(!f.size||f.size>2097152){notify({ok:false,message:'Выбери непустую копию до 2 МиБ.'});upload.value='';return;}
        afterAction='import-backup';
        result(f.arrayBuffer().then(importBackup),true);upload.value='';
    }});
    var reportHandle=null,reportPending=false;
    async function beginReport(){
        if(latest.busy||reportPending)return;
        reportPending=true;reportHandle=null;
        if(window.isSecureContext&&typeof window.showSaveFilePicker==='function'){
            try{reportHandle=await window.showSaveFilePicker({suggestedName:'xray-smart-diagnostic.log'});}
            catch(e){if(e.name==='AbortError'){reportPending=false;return;}}
        }
        afterAction='diagnose';
        try{
            var reply=await controlCall('diagnose');
            if(!reply.ok){reportPending=false;afterAction=null;notify(reply);return;}
            wasBusy=true;await refresh();
        }catch(e){reportPending=false;afterAction=null;notify({ok:false,message:String(e)});}
    }
    async function showReport(){
        var stream=null;
        try{
            var chunks=[],offset=0,token='',r;
            do{
                r=await diagnosticReport(offset,token);
                if(!r.ok||!r.token||(token&&token!==r.token))throw Error(r.message||'Отчёт изменился.');
                var bytes=Uint8Array.from(atob(r.chunk),function(c){return c.charCodeAt(0);});
                if(!bytes.length||r.offset!==offset+bytes.length)throw Error('Неполный отчёт.');
                offset=r.offset;token=r.token;chunks.push(bytes);
            }while(r.more);
            var file=new Blob(chunks,{type:'text/plain;charset=utf-8'});
            if(reportHandle){
                stream=await reportHandle.createWritable();
                await stream.write(file);await stream.close();stream=null;
            }else{
                download('xray-smart-diagnostic.log',file);
            }
            var saved=await diagnosticSaved(token);
            if(!saved.ok)notify({ok:false,message:'Не удалось подтвердить очистку журналов.'});
        }catch(e){
            if(stream)try{await stream.abort();}catch(ignore){}
            notify({ok:false,message:'Не удалось завершить выгрузку. '+String(e)});
        }finally{reportPending=false;reportHandle=null;}
    }
    var deviceBox=E('div');
    function normalizeDevice(id){
        if(/^vless:\/\//i.test(id)){
            var url=new URL(id),kind=(url.searchParams.get('type')||'tcp').toLowerCase();
            var proto=['quic','kcp','mkcp','hysteria'].includes(kind)?'udp':'tcp';
            if(!url.username||!url.port||!/^[a-z0-9][a-z0-9.-]{0,252}$/i.test(url.hostname)||+url.port<1)throw Error();
            return 'vpn:'+proto+':'+url.hostname.toLowerCase()+':'+url.port;
        }
        if(/^\d+(?:\.\d+){3}(?:\/32)?$/.test(id)){
            var octets=id.split('/')[0].split('.');
            if(octets.some(function(x){return x.length>3||Number(x)>255;}))throw Error();
            return octets.map(Number).join('.');
        }
        if(id.includes('/')){
            var a=id.split('/'),ip=a[0].split('.'),n=Number(a[1]);
            if(a.length!==2||!/^\d+$/.test(a[1])||n>32||ip.length!==4||ip.some(function(v){return !/^\d{1,3}$/.test(v)||+v>255;}))throw Error();
            return ip.map(function(v,i){return Number(v)&(255<<Math.max(0,Math.min(8,8+8*i-n)));}).join('.')+'/'+n;
        }
        if(!/^([0-9a-f]{2}:){5}[0-9a-f]{2}$/i.test(id))throw Error();
        return id.toLowerCase();
    }
    var deviceDirty=false;function saveDevices(v){if(latest.busy){notify({ok:false,message:'Дождись завершения текущей операции.'});return;}deviceDirty=true;return result(setExclusions(v));}
    var deviceRequest=0;
    function renderDevices(){var request=++deviceRequest;devicesCall().then(function(v){
        if(request!==deviceRequest)return;
        if(!Array.isArray(v.exclusions)||!Array.isArray(v.clients))throw Error('Не удалось прочитать исключения. Список не изменён.');
        var loadedAt=Date.now();
        function now(){return v.now?v.now+Math.floor((Date.now()-loadedAt)/1000):Math.floor(Date.now()/1000);}
        var exclusions=v.exclusions||[];excludedCount.textContent=String(exclusions.filter(function(x){return !x.until||x.until>(v.now||Date.now()/1000);}).length);deviceBox.replaceChildren();
        var table=E('table',{class:'table',style:'width:100%;border-collapse:collapse'},[E('tr',{},['Имя','Адрес','MAC / транспорт','Срок','Действия'].map(function(t){return E('th',{style:'text-align:left;padding:10px'},t);}))]);
        exclusions.forEach(function(row){
            var c=(v.clients||[]).find(function(x){return x.mac===row.id||x.ip===row.id;})||{};
            var name=row.hostname||(row.label!==row.id?row.label:'')||c.hostname||c.label||'Без имени';
            var remaining=row.until?Math.max(0,Math.ceil((row.until-(v.now||Date.now()/1000))/60))+' мин':'постоянно';
            var label=E('input',{type:'text',autocomplete:'off',maxlength:80,placeholder:'Название',value:name==='Без имени'?'':name});
            var minutes=E('input',{type:'number',min:0,max:525600,placeholder:'Без изменений'});
            var actions=E('td',{},[E('details',{},[E('summary',{},'Изменить'),label,'Минуты (0 — постоянно)',minutes,
                E('button',{class:'btn',click:function(){
                    var n=Number(minutes.value);if(!Number.isInteger(n)||n<0||n>525600)return;
                    if(minutes.value!=='')row.until=n?now()+n*60:0;
                    row.hostname=row.label=label.value.trim();saveDevices(JSON.stringify(exclusions));
                }},'Сохранить')]),E('button',{class:'btn',click:function(){saveDevices(JSON.stringify(exclusions.filter(function(x){return x!==row;})));}},'Снять')]);
            table.appendChild(E('tr',{},[name,row.id.indexOf(':')<0?row.id:c.ip||row.ip||'—',c.mac||row.mac||(row.id.indexOf(':')>=0?row.id:'—'),remaining].map(function(t){return E('td',{style:'padding:10px;border-bottom:1px solid #8883'},document.createTextNode(String(t)));}).concat([actions])));
        });deviceBox.appendChild(E('div',{style:'overflow:auto'},[table]));
        var select=E('select',{},[E('option',{value:''},'Выбери устройство')]);
        (v.clients||[]).forEach(function(c){select.appendChild(E('option',{value:c.mac},document.createTextNode((c.hostname||c.label||'Без имени')+' · '+c.ip+' · '+c.mac)));});
        var alias=E('input',{type:'text',autocomplete:'off',placeholder:'Название устройства или подсети',maxlength:80});
        var address=E('input',{type:'text',autocomplete:'off',autocapitalize:'off',autocorrect:'off',spellcheck:'false',
            'data-lpignore':'true','data-1p-ignore':'true','data-bwignore':'true','data-form-type':'other',
            placeholder:'MAC, IPv4/CIDR или VLESS',style:'flex:1 1 210px'});
        var term=E('select',{},[E('option',{value:'0'},'Постоянно'),E('option',{value:'1'},'На время')]),duration=E('input',{type:'number',min:1,max:525600,value:60,style:'width:90px'});
        select.addEventListener('change',function(){address.value='';var c=(v.clients||[]).find(function(x){return x.mac===select.value;});if(c)alias.value=c.hostname||c.label||'';});
        deviceBox.appendChild(E('p',{},'Для другого сервера вставь VLESS. Браузер передаст только адрес, порт и транспорт. Обход действует для всех соединений с этой целью.'));
        deviceBox.appendChild(E('div',{style:'display:flex;flex-wrap:wrap;gap:8px;margin-top:14px'},[select,address,alias,term,duration,' минут ',E('button',{class:'btn',click:function(){var id=address.value.trim()||select.value;if(!id)return;try{id=normalizeDevice(id);}catch(e){notify({ok:false,message:'Проверь адрес или ссылку VLESS.'});return;}if(id.startsWith('vpn:')){address.value='';if(!alias.value.trim())alias.value='VLESS';}var n=term.value==='0'?0:Number(duration.value);if(!Number.isInteger(n)||(term.value!=='0'&&n<1)||n>525600)return;var rows=exclusions.filter(function(x){return x.id!==id&&x.id!==id+'/32';});rows.push({id:id,hostname:alias.value.trim(),label:alias.value.trim(),until:n?now()+n*60:0});saveDevices(JSON.stringify(rows));}},'Исключить')]));
    }).catch(function(e){notify({ok:false,message:String(e)});});}


    var backupDownload=E('button',{class:'btn cbi-button',style:'margin:0 8px 8px 0',click:async function(){if(!await ask('Копия содержит открытые ключи, ссылку подписки, User-Agent и данные устройства. Никому её не отправляй. Сохранить на этом устройстве?'))return;exportBackup().catch(function(e){return {ok:false,message:String(e)};}).then(function(r){if(r.ok)download('xray-smart-'+new Date().toISOString().replace(/[:.]/g,'-')+'.json',r.backup);else notify(r);});}},'Экспорт копии');
    var backupUpload=E('button',{class:'btn cbi-button',style:'margin:0 8px 8px 0',click:function(){upload.click();}},'Импорт копии');

    var css=E('style',{},`
    .xs{line-height:1.55;overflow-wrap:anywhere;min-width:0}
    .xs *{box-sizing:border-box;min-width:0}
    .xs .btn,.xs select,.xs input{max-width:100%}
    .xs .btn{white-space:normal;height:auto;margin:3px 4px 3px 0}
    .xs .btn:disabled{opacity:.48;cursor:not-allowed;filter:grayscale(.75)}
    .xs .xs-row{display:flex;align-items:center;gap:10px;flex-wrap:wrap;margin:0 0 12px}
    .xs .xs-panel,.xs section{border:1px solid #8794a44d;border-radius:12px;padding:16px;margin:12px 0}
    .xs small{display:block;opacity:.8;font-size:13px;margin:4px 0}
    .xs .xs-alert:not(:empty){border-left:3px solid #ed992a;background:#ed992a12;padding:9px 12px;margin-top:12px}
    .xs .xs-job:not(:empty){margin-top:12px;font-size:14px}
    .xs .xs-row .btn[aria-pressed=true]{background:#08796f;border-color:#08796f;color:white}
    .xs .xs-choices{max-height:160px;overflow:auto;display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,190px),1fr));gap:6px;padding:6px}
    .xs .xs-choices label{cursor:pointer;white-space:normal}
    .xs .xs-row select{flex:1 1 155px}
    .xs .xs-board,.xs .xs-overview{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:12px;align-items:start;margin:12px 0}
    .xs .xs-overview section{border:1px solid #8794a455;border-radius:12px;min-width:0;overflow-wrap:anywhere}
    .xs .xs-overview p{margin:0 0 8px;line-height:1.45}
    .xs .xs-overview .btn{max-width:100%;white-space:normal;height:auto}
    .xs .xs-overview .xs-danger .btn{color:#e06b68;border-color:#cc595980}
    .xs .xs-overview section,.xs .xs-lane{margin:0;padding:14px}
    .xs .xs-overview h3,.xs .xs-overview h4{margin:0 0 7px;padding:0}
    .xs .xs-line{display:flex;align-items:center;justify-content:space-between;gap:6px;flex-wrap:wrap}
    .xs .xs-lane{border-top:3px solid var(--xs-accent)}
    .xs .xs-proxy{--xs-accent:#398ce0}.xs .xs-direct{--xs-accent:#12aa8e}.xs .xs-block{--xs-accent:#d9726b}
    .xs .xs-tags{display:flex;flex-wrap:wrap;gap:5px;max-height:285px;overflow:auto;margin-top:8px;align-content:start}
    .xs .xs-tag{display:inline-flex;align-items:center;gap:6px;text-align:left;overflow-wrap:anywhere;max-width:100%;white-space:normal;line-height:1.4;padding:5px 9px;border-radius:8px;border:1px solid #8794a455;background:#8294a314;color:inherit;cursor:pointer}
    .xs .xs-tag:hover,.xs .xs-tag:focus{border-color:var(--xs-accent)}
    .xs .xs-tag span{opacity:.7}.xs summary{cursor:pointer;padding:7px 0}
    .xs .xs-overview section{background:linear-gradient(155deg,#8392a010,transparent);padding:16px;border-radius:14px}
    .xs .xs-overview h3{font-size:17px;padding-bottom:10px;border-bottom:1px solid #8794a435;margin-bottom:12px}
    .xs .xs-overview .btn{margin:0 5px 7px 0!important;padding:6px 10px;border-radius:7px}

    .xs .xs-danger{border-top:1px solid #8794a433;margin-top:8px;padding-top:6px}
    .xs input,.xs select,.xs .btn{border-radius:7px}
    .xs .xs-key{padding:14px;margin:10px 0;border:1px solid #8794a455;border-radius:12px;background:#8392a008}
    .xs .xs-device{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,170px),1fr));gap:10px}
    .xs .xs-device label{display:grid;gap:4px;min-width:0}
    .xs .xs-key .xs-row{margin:10px 0}
    .xs .xs-key input{min-width:0;max-width:100%}
    .xs .xs-key .btn{margin:4px 6px 0 0}
    .xs table td{vertical-align:middle}
    .xs table .btn{margin:3px}
    @media(max-width:760px){.xs .xs-board,.xs .xs-overview{grid-template-columns:1fr}}
    .xs-app,.xs-dialog{--line:#2b3441;--muted:#a3b2c5;--mint:#4ceac2;--panel:#151b23;background:#0e1219;color:#f1f5fa;padding:clamp(12px,2vw,26px);border-radius:16px;font:15px/1.5 system-ui,sans-serif;color-scheme:dark;container-type:inline-size}
    .xs-app button,.xs-dialog button{cursor:pointer;color:inherit;font:inherit;border:0;background:transparent;box-shadow:none;text-shadow:none}
    .xs button:focus-visible,.xs summary:focus-visible{outline:2px solid #60e7cf;outline-offset:2px}
    .xs-app .btn,.xs-dialog .btn,.xs input,.xs textarea,.xs select{font:inherit;font-size:14px;color:#e4edf7;background:#202b36;border:1px solid #344454;box-shadow:none;text-shadow:none;padding:7px 11px;border-radius:9px;max-width:100%;height:auto}
    .xs input:not([type=checkbox]),.xs textarea,.xs select{background:#101720}
    .xs .btn:hover:not(:disabled),.xs button:hover:not(:disabled){color:var(--mint);border-color:#399887}
    .xs .xs-row .btn[aria-pressed=true]{background:#2b3745;color:white;border:0}
    .xs-app button:disabled{cursor:default}
    .xs-app .xs-top,.xs-app .xs-nav,.xs-main,.xs-bottom,.xs-app .xs-overview,.xs-setting,.xs-item,.xs-profile{display:flex;align-items:center;gap:16px}
    .xs-app .xs-top,.xs-setting{flex-wrap:wrap;justify-content:space-between}
    .xs-top strong{font-size:clamp(22px,3vw,30px);letter-spacing:-.7px}
    .xs-top strong:before{content:"✕";color:var(--mint);margin-right:12px}
    .xs-app small,.xs-muted,.xs-foot a,.xs-route span,.xs-item span:nth-child(2){color:var(--muted);opacity:1}
    .xs-app .xs-nav{margin:12px 0 18px;gap:clamp(10px,4cqw,42px);border-bottom:1px solid var(--line);flex-wrap:wrap}
    .xs-app .xs-nav button{padding:10px 0 12px;color:var(--muted);font-weight:600;border-bottom:3px solid transparent}
    .xs-nav button[aria-pressed=true]{border-color:var(--mint);color:var(--mint)}
    .xs-app .xs-main,.xs-app .xs-bottom,.xs-app .xs-overview{display:grid;grid-template-columns:36fr 62fr;align-items:stretch;margin:0 0 16px}
    .xs-app .xs-bottom{grid-template-columns:62fr 38fr}
    .xs-app .xs-overview{grid-template-columns:1fr 1fr}
    .xs-app section,.xs-app .xs-overview section{background:var(--panel);border:1px solid var(--line);border-radius:18px;margin:0;padding:clamp(14px,2cqw,24px)}
    .xs-app h3,.xs-app .xs-overview h3{margin:0;color:#f1f5fa;font-size:19px;border:0;padding:0 0 10px;background:transparent;line-height:1.4}
    .xs-app .xs-hero{position:relative;display:flex;flex-direction:column;justify-content:space-between;align-items:center;text-align:center;overflow:hidden;background:radial-gradient(circle at 50% 39%,#174d44,transparent 58%),var(--panel);min-height:388px}
    .xs-hero:before{content:"";position:absolute;inset:30% -18% 44%;transform:rotate(-8deg) skewY(4deg);opacity:.16;background:repeating-radial-gradient(ellipse at 60% 120%,transparent 0 9px,#49baaa 10px,transparent 11px);mask-image:linear-gradient(transparent,black,transparent);pointer-events:none}
    .xs-hero .xs-line{width:100%;font-size:14px}
    .xs-hero .xs-line:first-child span:first-child{color:#fac17a}
    .xs-hero[data-on=true] .xs-line:first-child span:first-child,.xs-source .xs-add{color:var(--mint)}
    .xs-hero .xs-line:first-child span:first-child:before{content:"●";font-size:10px;margin-right:8px}
    .xs-hero .xs-line:first-child span+span{font-variant-numeric:tabular-nums;color:var(--muted)}
    .xs-hero>.xs-route{margin-top:16px;padding-top:16px;border-top:1px solid var(--line)}
    .xs-hero .xs-state>strong{font-size:clamp(20px,2.4cqw,28px)}
    .xs-hero .xs-muted{max-width:100%;overflow:auto;max-height:54px}
    .xs-hero .xs-power{width:clamp(122px,14cqw,172px);aspect-ratio:1;border-radius:50%;background:#364654;box-shadow:0 0 0 12px #172831,0 0 0 13px #475866,0 0 0 26px #162429,0 0 0 27px #344652;margin:42px 0;position:relative;display:grid;place-items:center}
    .xs-hero[data-on=true] .xs-power{background:linear-gradient(#55f7d0,#1bcca7);box-shadow:0 0 0 12px #194842,0 0 0 13px #288774,0 0 0 26px #173a38,0 0 0 27px #23534e,0 0 68px #32edc33b}
    .xs-hero .xs-power:disabled{opacity:.63}
    .xs-power span{width:42%;aspect-ratio:1;border:clamp(5px,.6cqw,8px) solid #d5e0e6;border-top-color:transparent;border-radius:50%;position:relative}
    .xs-hero[data-on=true] .xs-power span{border-color:#103a35;border-top-color:transparent}
    .xs-power span:after{content:"";position:absolute;top:-18%;height:62%;left:44%;width:12%;border-radius:8px;background:#d5e0e6}
    .xs-hero[data-on=true] .xs-power span:after{background:#103a35}
    .xs-app section.xs-source{max-height:480px;display:flex;flex-direction:column;overflow:hidden;padding:0;--pad:clamp(14px,2cqw,24px)}
    .xs-app .xs-source>.xs-line:first-child{flex:none;padding:14px var(--pad);margin:0;background:var(--panel);border-bottom:1px solid var(--line)}
    .xs-source-scroll{min-height:0;flex:1 1 auto;overflow:auto;scrollbar-width:thin;padding:8px var(--pad) var(--pad)}
    .xs-source .xs-line>.xs-row{margin:0 auto 0 0;background:#0e131a;border-radius:12px;padding:4px;gap:2px}
    .xs-source .xs-line>.xs-row .btn{flex:auto;margin:0;background:transparent;border:0;color:var(--muted);font-weight:600;padding:8px 14px}
    .xs-source .xs-line>.xs-row .btn[aria-pressed=true]{color:white;background:#2b3745}
    .xs-source-head{margin:6px 0 10px}
    .xs-source-head .btn,.xs-source .xs-add,.xs-source .xs-more{padding:6px;background:none;border:0}
    .xs-source-head .btn,.xs-source .xs-more{color:var(--muted)}
    .xs-source .xs-profile,.xs-net .xs-item{width:100%;text-align:left;padding:14px 10px;gap:12px;min-height:54px;border-bottom:1px solid var(--line);border-radius:0}
    .xs-profile strong,.xs-item span:first-child{flex:1}
    .xs-profile small{margin:0;white-space:nowrap}
    .xs-symbol{font-size:23px;color:var(--mint);line-height:1.1}
    .xs-profile span:last-child{font-size:21px;color:#718396}
    .xs-source .xs-profile[aria-pressed=true]{background:#163630;border:1px solid #286453;color:var(--mint);border-radius:11px}
    .xs-profile[aria-pressed=true] span:last-child{color:var(--mint)}
    .xs-net .xs-item{padding:12px 0}.xs-net .xs-item:last-child,.xs-source .xs-profile:last-child:not([aria-pressed=true]){border:0}
    .xs-foot{font-size:13px;margin-top:18px}
    .xs-app .xs-setting,.xs-app .xs-update,.xs-client{border-top:1px solid var(--line);padding:14px 0}
    .xs-setting>div{flex:1 1 165px}.xs-setting .btn{margin:0!important}
    .xs-app .xs-danger .btn{background:#342126;color:#ff9997}
    .xs-app .xs-overview{grid-template-columns:repeat(auto-fit,minmax(min(100%,330px),1fr));align-items:start}
    .xs-app .xs-update,.xs-state,.xs-icons{display:flex;align-items:center;gap:8px}
    .xs-app .xs-update{justify-content:space-between}
    .xs-icons{flex:none;gap:6px}
    .xs-date strong{font-size:14px;display:inline-block;margin-right:10px}
    .xs-date strong+strong{color:var(--mint);font-weight:500;font-size:13px;font-variant-numeric:tabular-nums}
    .xs-app .xs-date p,.xs-app .xs-date small{font-size:12px;margin:2px 0 0;color:var(--muted);line-height:1.35}
    .xs-app .xs-icon{display:grid;place-items:center;width:36px;height:36px;min-height:0;padding:0;border-radius:11px;background:#21303e;color:#b9cddd;border:1px solid var(--line);flex:none}
    .xs-app .xs-icon:hover,.xs-app .xs-icon:focus-visible{border-color:var(--mint);color:var(--mint)}
    .xs-app .xs-icon:disabled{opacity:.42}
    .xs-app .xs-install{background:#12564f;color:var(--mint)}
    .xs-app .xs-icon span{background:currentColor;width:19px;height:19px;-webkit-mask:var(--glyph) center/contain no-repeat;mask:var(--glyph) center/contain no-repeat}
    .xs-check{--glyph:url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='none' stroke='black' stroke-width='2' stroke-linecap='round' stroke-linejoin='round'%3E%3Cpath d='M21 10a9 9 0 0 0-16-4L3 9m0-6v6h6M3 14a9 9 0 0 0 16 4l2-3m0 6v-6h-6'/%3E%3C/svg%3E")}
    .xs-install{--glyph:url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='none' stroke='black' stroke-width='2' stroke-linecap='round' stroke-linejoin='round'%3E%3Cpath d='M12 3v12m-5-5 5 5 5-5M4 16v4h16v-4'/%3E%3C/svg%3E")}
    .xs-restart{--glyph:url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='none' stroke='black' stroke-width='2' stroke-linecap='round' stroke-linejoin='round'%3E%3Cpath d='M3 11a9 9 0 1 1 2 7M3 4v7h7'/%3E%3C/svg%3E")}
    .xs-app .xs-hero .xs-restart{width:32px;height:32px}
    .xs-app .xs-state{justify-content:center;flex-wrap:wrap}

    .xs-app .xs-alert:not(:empty),.xs-app .xs-job:not(:empty){margin:0 0 12px}
    .xs-app .xs-job,.xs-source p{font-size:13px;color:var(--muted)}
    .xs-dialog{max-height:70vh;overflow:auto;margin-bottom:12px}
    .xs-dialog table,.xs-dialog th,.xs-dialog td{background:transparent;color:inherit}
    @container(max-width:750px){
        .xs-app .xs-main,.xs-app .xs-bottom,.xs-app .xs-overview,.xs-app .xs-board{grid-template-columns:1fr}
        .xs-app .xs-hero{min-height:300px}.xs-hero .xs-power{width:108px;margin:33px 0}
        .xs-top small{font-size:12px}.xs-app .xs-top{gap:4px}.xs-app .xs-nav{font-size:clamp(11px,3.55cqw,15px);gap:3cqw}
        .xs-source .xs-line>.xs-row .btn{padding:8px;font-size:13px}.xs-source .xs-line>.xs-row{width:100%}
        .xs-source .xs-profile{gap:7px;font-size:14px;padding:10px 5px}
        .xs-source .xs-profile small{font-size:11px}
    }

    @media(max-width:760px){.xs-app .xs-main,.xs-app .xs-bottom,.xs-app .xs-overview{grid-template-columns:1fr}}
    .xs-app .xs-source .xs-profile strong{white-space:normal;text-align:left}
    .xs-app .xs-source .xs-key{padding:10px 12px}
    .xs-app .xs-lane{border-top:3px solid var(--xs-accent)}
    .xs-app .xs-hero .xs-power{padding:0;min-height:0;height:auto}
    .xs-app .xs-top strong{color:#f1f5fa}
    .xs-app .xs-source .xs-profile,.xs-app .xs-item{white-space:normal;height:auto}
    .xs-app button,.xs-app select,.xs-dialog select{max-width:100%}
    .xs [hidden]{display:none!important}
    `);
    var nav=E('div',{class:'xs-nav'}),body=E('div'),tabs=[],activeTab=0;
    var heading=E('strong'),sourceName=E('div',{class:'xs-muted'}),lanState=E('span'),clock=E('span'),routeName=E('strong');
    var nodeNames=[],clockStart=0,clockBase=0;
    var power=E('button',{class:'xs-power',type:'button',click:async function(){
        if(latest.busy||power.disabled)return;
        var action=latest.enabled?'disable':'enable';
        if(action==='disable'&&!await ask('Отключить Xray Smart? Трафик LAN пойдёт напрямую.'))return;
        power.disabled=true;afterAction=action;result(controlCall(action));
    }},[E('span')]);
    var restart=iconButton(button('Перезапустить','restart','Перезапустить Xray Smart? Связь может ненадолго прерваться.'),'restart','Перезапустить службу');
    var hero=E('section',{class:'xs-hero'},[
        E('div',{class:'xs-line'},[lanState,clock]),power,E('div',{class:'xs-state'},[heading,restart]),sourceName,
        E('div',{class:'xs-line xs-route'},[E('span',{},'Маршрутизация'),routeName])
    ]);
    function tickClock(){
        var n=Math.floor(clockBase+(Date.now()-clockStart)/1000);
        clock.textContent=clockStart?[Math.floor(n/3600),Math.floor(n/60)%60,n%60].map(function(a){return String(a).padStart(2,'0');}).join(':'):'';
    }
    function overview(s){
        var on=!!(s.running&&s.enabled&&s.intercept&&!s.degraded);
        hero.setAttribute('data-on',String(on));
        lanState.textContent=s.lan==='held'?'Перехват приостановлен':s.lan==='partial'?'Неполные правила':s.intercept?'Перехват LAN':'LAN напрямую';
        heading.textContent=on?'Подключено':!s.enabled?'Выключено':!s.running?'Служба остановлена':s.degraded?'Нет доступных узлов':'Нет перехвата';
        restart.disabled=!!s.busy||!s.enabled;
        power.disabled=!!s.busy||(!s.enabled&&!(s.nodes||[]).length);
        power.title=s.enabled?'Выключить Xray Smart':'Включить Xray Smart';
        power.setAttribute('aria-label',power.title);power.setAttribute('aria-pressed',String(!!s.enabled));
        sourceName.textContent=s.subscription?connectionName(savedName,'Подписка'):s.manualJSON?activeJSONName||'Ручной JSON':s.active_node?nodeNames[s.active_node-1]||'Ключ № '+s.active_node:'Ручные ключи';
        routeName.textContent=s.subscription?'Свои правила и подписка':s.manualJSON?'Свои правила и JSON':'Свои правила';
        if(s!==lastStatus){
            clockBase=Number(s.uptime);clockStart=s.running&&s.uptime!=null&&clockBase>=0?Date.now():0;
            tickClock();lastStatus=s;
        }

        if(more)more.hidden=sourceMode!=='manual';
        if(sourceMode!=='manual')switcher.hidden=true;
        if(sourceMode==='manual'&&extracting)switcher.hidden=true;
    }
    var lastStatus=null,excludedCount=E('span'),dnsValue=E('span');
    function dismiss(){closePanel();}
    function dialog(name,contents){
        openPanel(name,[E('div',{class:'xs xs-dialog'},contents),E('button',{class:'btn',click:dismiss},'Закрыть')]);
    }
    function networkItem(title,value,click){
        return E('button',{class:'xs-item',click:click},[E('span',{},title),value,E('span',{},'›')]);
    }
    function showDevices(){
        dialog('Исключения',[E('p',{},'MAC действует для IPv4 и IPv6. Адрес или подсеть IPv4 — только для IPv4.'),deviceBox]);
        deviceBox.replaceChildren('Загрузка…');renderDevices();
    }
    function mountInputs(){
        sourceContainer.replaceChildren();manualContainer.replaceChildren();
        if(activeTab!==0||!sourceMode)return;
        if(!sourceForm.hidden)sourceContainer.appendChild(sourceForm);
        if(!links.hidden)manualContainer.appendChild(links);
    }
    var details=E('section'),origin=0;
    function openPanel(title,nodes){
        if(activeTab!==3)origin=activeTab;
        details.replaceChildren(E('h3',{},title),...nodes);activate(3);
    }
    function closePanel(){activate(origin);}
    function activate(n){
        if(activeTab===3&&n!==3){details.replaceChildren();}
        activeTab=n;mountInputs();
        tabs.forEach(function(t,i){t.hidden=i!==n;});
        nav.hidden=!n;
        if(n)nav.scrollIntoView({block:'start'});
    }
    nav.appendChild(E('button',{type:'button',click:function(){activate(0);}},'← Главная'));
    function tab(title,items){
        var panel=E('div',{'aria-label':title},items);
        tabs.push(panel);body.appendChild(panel);
    }
    function row(name,desc,btn){
        return E('div',{class:'xs-setting'},[E('div',{},[E('strong',{},name),E('small',{},desc)]),btn]);
    }
    var backups=E('section',{},[E('h3',{},'Резервные копии'),
        row('Экспорт копии','Все настройки, ключи и подписка на ПК',backupDownload),
        row('Импорт копии','Восстановить настройки из файла на ПК',backupUpload),upload]);
    var danger=E('section',{class:'xs-danger'},[E('h3',{},'Сброс и удаление'),
        row('Сброс настроек','Удалить настройки и локальный автобэкап',button('Сбросить все настройки','reset-settings','Выключить службу, удалить ключи, автобэкап и подписку, сбросить маршруты, исключения и проверки? Сначала сделай экспорт копии. LAN пойдёт напрямую.')),
        row('Удаление панели','Удалить Xray Smart и его настройки',button('Удалить Xray Smart','uninstall','Удалить Xray Smart, настройки и локальный автобэкап? Сначала скачай бэкап на ПК.'))]);
    renderDevices();
    var pendingDNS;
    var net=data[2]||{},mode=E('select',{class:'cbi-input-select'},[
        E('option',{value:'default'},'Стандартные DNS Xray Smart'),
        E('option',{value:'profile'},'Из подписки или ручного JSON'),
        E('option',{value:'custom'},'Свои серверы')
    ]),servers=E('textarea',{rows:4,style:'width:100%;margin:12px 0',placeholder:'1.1.1.1\ntcp://9.9.9.9\nhttps://cloudflare-dns.com/dns-query'}),
    capture=E('input',{type:'checkbox'}),info=E('p');
    mode.value=net.mode||'default';servers.value=(net.servers||[]).join('\n');capture.checked=!!net.capture;
    function dnsView(){
        servers.hidden=mode.value!=='custom';
        info.textContent=mode.value==='profile'?'Если в профиле нет DNS, действуют стандартные серверы. Старую подписку нужно обновить один раз.':
            mode.value==='custom'?'До 8 серверов по одному в строке. IPv4, TCP или HTTPS. Запросы отправляются напрямую.':'1.1.1.1, 8.8.8.8 и 77.88.8.8 напрямую.';
    }
    mode.onchange=dnsView;dnsView();
    var dnsPanel=E('section',{class:'xs-panel'},[E('h3',{},'DNS для Xray'),mode,info,servers,
        E('label',{},[capture,' Перехватывать DNS устройств LAN (IPv4, TCP и UDP, порт 53)']),
        E('p',{},'Исключения сохраняются. Запросы к роутеру тоже попадут в Xray. Локальные имена могут перестать работать. DoH и DoT устройств не перехватываются.'),
        E('button',{class:'btn cbi-button-action',click:function(){
            var list=servers.value.split(/\r?\n/).map(function(x){return x.trim();}).filter(Boolean);
            if(mode.value==='custom'&&(!list.length||list.length>8)){notify({ok:false,message:'Укажи от 1 до 8 DNS-серверов.'});return;}
            pendingDNS={mode:mode.value,servers:mode.value==='custom'?list:(net.servers||[]),capture:!!capture.checked};
            dismiss();result(setDNS(JSON.stringify(pendingDNS)),'dns');
        }},'Сохранить DNS')]);
    function dnsLabel(){
        dnsValue.textContent=net.mode==='custom'?'Свои серверы':net.mode==='profile'?(latest.subscription?'Из подписки':'Из профиля'):'Стандартные';
    }
    function showDNS(){
        mode.value=net.mode||'default';servers.value=(net.servers||[]).join('\n');capture.checked=!!net.capture;dnsView();
        dialog('DNS',[dnsPanel]);
    }
    var dateCells=[];
    function dateRow(label,i,info,install){
        var installed=E('strong'),checked=E('small');
        dateCells.push([installed,checked]);
        return E('div',{class:'xs-update'},[
            E('div',{class:'xs-date'},[E('strong',{},label),installed,checked,info]),
            E('div',{class:'xs-icons'},[iconButton(checks[i],'check','Проверить · '+label),
                iconButton(install,'install','Установить обновление · '+label)])
        ]);
    }
    function stamp(value){
        var date=new Date(value);
        return value&&Number.isFinite(date.getTime())?date.toLocaleString('ru-RU',{day:'2-digit',month:'2-digit',year:'numeric',hour:'2-digit',minute:'2-digit'}):'нет данных';
    }
    function paintDates(s){
        [[s.last_update,s.geo_checked_at],[s.smart_date,(s.github||{}).checked],[s.core_date,s.core_checked_at]].forEach(function(pair,i){
            dateCells[i][0].textContent=stamp(pair[0]);
            dateCells[i][1].textContent='Проверка · '+stamp(pair[1]);
        });
    }
    var datesPanel=E('section',{},[E('h3',{},'Последнее обновление'),
        dateRow('Базы DAT',2,datInfo,datInstall),dateRow('Xray Smart',0,githubText,installUpdate),
        dateRow('Ядро Xray',1,coreInfo,coreInstall),updateNote]);
    var network=E('section',{class:'xs-net'},[E('h3',{},'Управление'),
        networkItem('Маршрутизация',E('span'),function(){activate(1);}),
        networkItem('Исключения',excludedCount,showDevices),networkItem('DNS',dnsValue,showDNS),
        networkItem('Данные для диагностики',E('span'),beginReport),
        E('small',{},'Полные журналы ошибок могут содержать адреса и данные подключения. Проверь файл перед отправкой.'),
        networkItem('Настройки',E('span'),function(){activate(2);})]);
    tab('Главная',[E('div',{class:'xs-main'},[hero,subPane]),E('div',{class:'xs-bottom'},[datesPanel,network])]);
    tab('Маршрутизация',[E('section',{},[
        E('div',{class:'xs-line'},[E('h3',{},'Маршрутизация'),E('label',{},['Если нет совпадений ',fallbackSelect])]),
        routeHelp,routeGrid,save,button('Обновить DAT','update-geo'),routeFooter])]);
    tab('Настройки',[E('div',{class:'xs-overview'},[backups,danger])]);
    tab('Раздел',[details]);
    renderRoutes(data[1]);setStatus(data[0]);dnsLabel();activate(0);

    poll.add(refresh,10);
    poll.add(function(){if(!document.hidden&&activeTab===0)tickClock();return Promise.resolve();},1);
    subLoad(false).then(loadManualLinks).then(function(v){
        renderLinks(v.links||[],v.revision);setStatus(latest);
    }).catch(function(){subMessage.textContent='Нет доступа к подключениям. Проверь права LuCI и обнови страницу.';});
    return E('div',{class:'xs xs-app'},[css,E('div',{class:'xs-top'},[E('strong',{},'Xray Smart'),versions]),
        nav,notice,job,confirmation,body,E('div',{class:'xs-foot'},[
        E('a',{href:'https://github.com/mynameisvyach/Xray-Smart',rel:'noreferrer noopener',target:'_blank'},'Xray Smart  ·  @mynameisvyach')])]);
 },handleSaveApply:null,handleSave:null,handleReset:null
});
XRAY_LUCI
    chmod 644 /www/luci-static/resources/view/xray-smart/status.js
    ui_hash=$(sha256sum /www/luci-static/resources/view/xray-smart/status.js | cut -c1-16)
    rm -f /www/luci-static/resources/view/xray-smart/status-*.js
    mv /www/luci-static/resources/view/xray-smart/status.js "/www/luci-static/resources/view/xray-smart/status-$ui_hash.js"
    chmod 755 /www/luci-static/resources/view/xray-smart
    chmod 644 "/www/luci-static/resources/view/xray-smart/status-$ui_hash.js"
    cat > /usr/share/luci/menu.d/xray-smart.json <<XRAY_LUCI_MENU
{"admin/services/xray-smart":{"title":"Xray Smart","order":95,"action":{"type":"view","path":"xray-smart/status-$ui_hash"},"depends":{"acl":["xray-smart"]}}}
XRAY_LUCI_MENU
    cat > /usr/share/rpcd/acl.d/xray-smart.json.new <<'XRAY_LUCI_ACL'
{"xray-smart":{"description":"Xray Smart status and controls","read":{"ubus":{"xray-smart":["status","categories","core","configuration","devices","healthSettings"]}},"write":{"ubus":{"xray-smart":["subscription","subscriptionAction","links","exportBackup","upgrade","control","diagnosticReport","diagnosticSaved","setLink","selectLink","addLink","deleteLink","setCategories","importBackup","setExclusions","setHealthSettings","setDNS","dnsSettings"]}}}}
XRAY_LUCI_ACL
    if ! cmp -s /usr/share/rpcd/acl.d/xray-smart.json.new /usr/share/rpcd/acl.d/xray-smart.json;then rpc_changed=yes;fi
    mv -f /usr/share/rpcd/acl.d/xray-smart.json.new /usr/share/rpcd/acl.d/xray-smart.json
    rm -f /tmp/luci-indexcache*
    rm -rf /tmp/luci-modulecache
    if [ "$rpc_changed" = yes ];then /etc/init.d/rpcd restart >/dev/null 2>&1 || true;fi
    printf '%s\n' 'v1.1.5' > "$ROOT/version"
    date -Iseconds > "$ROOT/last-smart-update"
    echo 2026122606 > "$ROOT/release-sequence"
    if [ -s "$ROOT/github-offer.json" ] && ! jq -e --argjson current "$(cat "$ROOT/release-sequence")" '.sequence>$current' "$ROOT/github-offer.json" >/dev/null;then rm -f "$ROOT/github-offer.json";fi
    rm -f /tmp/xray-smart-github.json
}

check_nodes() {
    # Shared controller checks all configured nodes concurrently and applies API selection.
    XRAY_HEALTH_FORCE=1 sh "$SYSTEM/health.sh"
}

install_cron() (
    touch /etc/crontabs/root
    cron_tmp=$(mktemp /tmp/xray-smart-cron.XXXXXX)
    trap 'rm -f "$cron_tmp"' EXIT
    trap 'exit 1' HUP INT TERM
    awk '!/#[[:space:]]*xray-smart[[:space:]]*$/ && !/\/usr\/libexec\/xray-smart\/(health|subscription|geo-update|github-update)[.]sh/' /etc/crontabs/root > "$cron_tmp"
    cat >> "$cron_tmp" <<'XRAY_CRON'
0,15,30,45 * * * * /bin/sh /usr/libexec/xray-smart/midnight.sh >/dev/null 2>&1 # xray-smart
* * * * * /bin/sh /usr/libexec/xray-smart/health.sh watchdog >/dev/null 2>&1 # xray-smart
43 */12 * * * /bin/sh /usr/libexec/xray-smart/subscription.sh daily >/dev/null 2>&1 # xray-smart

XRAY_CRON
    cat "$cron_tmp" > /etc/crontabs/root
    /etc/init.d/cron restart >/dev/null 2>&1 || true
)

install_manager() {
    cat > /usr/libexec/xray-smart/actions.sh <<'XRAY_MENU'
#!/bin/sh
set -eu
umask 077
ROOT=/etc/xray-smart
INSTALLER=/usr/libexec/xray-smart/installer.sh
SYSTEM=/usr/libexec/xray-smart
. "$SYSTEM/runtime.sh"
[ "${1:-}" = diagnose ] || smart_rotate_logs
FW=$ROOT/firewall.sh
LINKS=$ROOT/links.txt
case "${1:-}" in
    add-link|set-link|delete-link)
        if smart_profile_active; then
            LINKS=$ROOT/manual-links.txt
            if [ ! -f "$LINKS" ]; then umask 077; : > "$LINKS"; fi
        fi ;;
esac
CONF=/etc/xray-smart/config.json

disable() {
    smart_detach
    rm -f "$ROOT/enabled"
    rm -f "$ROOT/degraded" "/tmp/xray-smart-healthy"
    /etc/init.d/xray-smart disable 2>/dev/null || true
    /etc/init.d/xray-smart stop 2>/dev/null || true
    echo "Перехват и Xray отключены."
}

# Only health.sh may release interception after a confirmed failure of the nodes.
ready_nodes() {
    if XRAY_HEALTH_FORCE=1 sh "$SYSTEM/health.sh";then
        nft list table ip xray_smart >/dev/null 2>&1 || { echo 'Проверь перехват LAN.';return 1; }
        echo 'Xray и перехват LAN включены.'
    elif [ "$?" = 75 ];then
        echo 'Проверка продолжится в фоне.'
    elif [ -f "$ROOT/degraded" ];then
        echo 'Нет доступных узлов. Фоновые проверки продолжатся.'
    else
        echo 'Проверка не завершена. Проверь журнал управления.'
        return 1
    fi
}
enable() {
    [ -s "$LINKS" ] || return 1
    touch "$ROOT/enabled"
    /etc/init.d/xray-smart enable
    if ! smart_running;then
        /etc/init.d/xray-smart start
        smart_wait || { echo 'Xray не запустился. Проверь логи.'; return 1; }
    fi
    ready_nodes
}
restart() {
    [ -f "$ROOT/enabled" ] || { echo 'Сначала включи сервис.'; return 1; }
    XS_RELOAD=1 /etc/init.d/xray-smart restart
    if ! smart_wait; then
        smart_detach
        echo 'Xray не запустился, перехват снят.'
        return 1
    fi
    ready_nodes
}

apply_links() {
    if [ "$LINKS" = "$ROOT/manual-links.txt" ];then
        if [ -s "$1" ];then sh "$INSTALLER" validate-links "$1" || return 1;fi
        chmod 600 "$1" && mv -f "$1" "$LINKS" || return 1
        echo 'Ручные ключи сохранены. Активное подключение не менялось.'
        return 0
    fi
    smart_storage_ready || return 1
    candidate=$1
    if [ -d /tmp/xray-smart-restore.lock ]; then
        echo 'Дождись завершения восстановления бэкапа.' >&2
        rm -f "$candidate"
        return 1
    fi
    if [ -d /tmp/xray-smart-update.lock ]; then
        echo 'Дождись завершения обновления баз.' >&2
        rm -f "$candidate"
        return 1
    fi
    if cmp -s "$candidate" "$LINKS"; then
        rm -f "$candidate"
        echo 'Ссылка не изменилась. Перезапуск не требуется.'
        return 0
    fi
    if ! sh "$INSTALLER" render "$candidate"; then
        rm -f "$candidate"
        echo 'Ссылки не приняты, рабочий конфиг остался прежним.' >&2
        return 1
    fi
    mv -f "$candidate" "$LINKS"
    chmod 600 "$LINKS"
    rm -f /tmp/xray-smart-node-probe-*
    if [ -f "$ROOT/enabled" ]; then
        ready=no
        for attempt in 1 2 3; do
            if smart_running && sh "$INSTALLER" check-nodes "$LINKS"; then ready=yes; break
            elif [ "$?" = 75 ];then echo 'Ключи сохранены. Проверка продолжится в фоне.';return 0;fi
            sleep 2
        done
        if [ "$ready" != yes ]; then
            echo 'Ключи сохранены. Проверка не завершена, повтор в фоне.'
            return 0
        fi
        rm -f "$ROOT/degraded"
        sh "$FW"
    fi
    echo 'Список VLESS-узлов применён.'
}

set_link_file() {
    index=$1
    input=$2
    case "$index" in ''|*[!0-9]*) echo 'Неверный номер ключа.'; return 1 ;; esac
    [ "$index" -ge 1 ] && [ "$index" -le "$(awk 'END{print NR+0}' "$LINKS")" ] || return 1
    [ -f "$input" ] || return 1
    [ "$(wc -c < "$input")" -le 2049 ] || return 1
    link=$(cat "$input")
    [ "${#link}" -le 2048 ] && [ "$(printf "%s" "$link" | wc -l)" -eq 0 ] || return 1
    case "$link" in vless://*) ;; *) echo 'Нужна ссылка vless://'; return 1;; esac
    tmp=$(mktemp /tmp/xray-smart-links.XXXXXX)
    trap 'rm -f "$tmp"' EXIT
    trap 'exit 1' HUP INT TERM
    line_number=1
    while IFS= read -r existing || [ -n "$existing" ]; do
        if [ "$line_number" -eq "$index" ]; then printf '%s\n' "$link"; else printf '%s\n' "$existing"; fi
        line_number=$((line_number+1))
    done < "$LINKS" > "$tmp"
    original=$(sed -n "${index}p" "$LINKS")
    if [ "${original%%#*}" = "${link%%#*}" ] && ! smart_profile_active; then
        chmod 600 "$tmp"
        mv "$tmp" "$LINKS"
        return 0
    fi
    apply_links "$tmp"
}

add_link_file() {
    input=$1
    [ "$(awk 'END{print NR+0}' "$LINKS")" -lt 64 ] || { echo 'Можно добавить не больше 64 ключей.'; return 1; }
    [ -f "$input" ] && [ "$(wc -c < "$input")" -le 2049 ] || return 1
    link=$(cat "$input")
    [ "${#link}" -le 2048 ] && [ "$(printf "%s" "$link" | wc -l)" -eq 0 ] || return 1
    case "$link" in vless://*) ;; *) echo 'Нужна ссылка vless://'; return 1;; esac
    tmp=$(mktemp /tmp/xray-smart-links.XXXXXX)
    trap 'rm -f "$tmp"' EXIT
    trap 'exit 1' HUP INT TERM
    awk '{print}' "$LINKS" > "$tmp"
    printf '%s\n' "$link" >> "$tmp"
    apply_links "$tmp"
}

delete_link() {
    index=$1
    case "$index" in ''|*[!0-9]*) echo 'Неверный номер ключа.'; return 1 ;; esac
    count=$(awk 'END{print NR+0}' "$LINKS")
    [ "$LINKS" = "$ROOT/manual-links.txt" ] || [ "$count" -ge 2 ] || { echo 'Последний ключ удалить нельзя.'; return 1; }
    [ "$index" -ge 1 ] && [ "$index" -le "$count" ] || { echo 'Список изменился. Обнови страницу.';return 1; }
    tmp=$(mktemp /tmp/xray-smart-links.XXXXXX)
    trap 'rm -f "$tmp"' EXIT
    trap 'exit 1' HUP INT TERM
    awk -v n="$index" 'NR!=n {print}' "$LINKS" > "$tmp"
    if [ "$LINKS" = "$ROOT/manual-links.txt" ] && [ "$count" = 1 ];then
        rm -f "$LINKS"
        echo 'Последний сохранённый VLESS удалён. Активный профиль сохранён.'
        return 0
    fi
    apply_links "$tmp"
}

set_categories() {
    source_mode=$(smart_source) || return 1
    smart_storage_ready || return 1
    source=$1
    [ ! -d /tmp/xray-smart-restore.lock ] || { echo 'Идёт восстановление бэкапа.'; return 1; }
    candidate=$(mktemp /tmp/xray-smart-routes.XXXXXX)
    local_check=''
    trap 'rm -f "$candidate"; if [ -n "$local_check" ]; then rm -rf "$local_check"; fi' EXIT
    trap 'exit 1' HUP INT TERM
    if ! ucode "$SYSTEM/routes.uc" normalize "$source" "$candidate"; then rm -f "$candidate"; return 1; fi
    local_check=$(mktemp -d /tmp/xray-smart-local-routes.XXXXXX)
    mixed=''
    if [ "$source_mode" != keys ];then mixed=mixed;fi
    ucode "$SYSTEM/routes.uc" categories "$candidate" "$local_check/categories.json" "$mixed"
    missing=no
    for kind in geosite geoip; do
        jq -c --arg k "$kind" '[.[$k][] | ascii_upcase]' "$local_check/categories.json" > "$local_check/wanted.json"
        if [ "$(jq 'length' "$local_check/wanted.json")" -gt 0 ]; then
            if [ ! -f "$ROOT/geo/$kind.dat" ] || ! ucode "$SYSTEM/geo-compact.uc" \
                "$ROOT/geo/$kind.dat" /dev/null "$local_check/wanted.json" "$local_check/catalog.json" > "$local_check/check.log" 2>&1; then
                missing=yes
            fi
        fi
    done
    rm -rf "$local_check"
    if [ "$missing" = yes ]; then
        mv -f "$candidate" "$ROOT/pending-routes.json"
        echo 'Маршруты сохранены в ожидании DAT. Новых категорий нет в локальной базе: нажми «Обновить DAT» или дождись планового обновления. Пока действуют предыдущие маршруты.'
        return 0
    fi
    if ! sh "$INSTALLER" render "$LINKS" "$candidate"; then
        rm -f "$candidate"
        echo 'Конфиг не прошёл проверку. Прежние маршруты сохранены.'
        return 1
    fi
    mv -f "$candidate" "$ROOT/routes.json"
    ucode "$SYSTEM/routes.uc" categories "$ROOT/routes.json" "$ROOT/categories.json" "$mixed"
    rm -f "$ROOT/pending-routes.json"
    if [ -f "$ROOT/enabled" ]; then sh "$SYSTEM/health.sh" >/dev/null 2>&1 || true; fi
    echo 'Маршруты сохранены и применены без загрузки DAT.'

}

reset_settings() {
    smart_storage_ready
    smart_health_lock || return 1
    trap 'smart_health_unlock' EXIT
    ucode "$SYSTEM/health-settings.uc" defaults > "$ROOT/health-settings.json.new"
    disable
    mv "$ROOT/health-settings.json.new" "$ROOT/health-settings.json"
    cp "$ROOT/default-routes.json" "$ROOT/routes.json"
    : > "$LINKS"
    echo '[]' > "$ROOT/exclusions.json"
    rm -rf /tmp/xray-smart-endpoints
    rm -f /tmp/xray-smart-dat-comparison /tmp/xray-smart-dat-phase /tmp/xray-smart-dat-memory /tmp/xray-smart-dat-check /tmp/xray-smart-dat-offer /tmp/xray-smart-active-node
    rm -f "$ROOT/dns.json" "$ROOT"/import-seed "$ROOT"/subscription.json "$ROOT"/saved-subscription.json "$ROOT"/manual-links.txt "$ROOT"/manual-json.json "$ROOT"/profile.json "$ROOT"/pending-routes.json "$ROOT"/categories.json "$CONF" /tmp/xray-smart-pauses /tmp/xray-smart-sub-* /tmp/xray-smart-node-probe-* /tmp/xray-smart-miss
    smart_detach
    rm -f "$ROOT/backup/before-manager-update.json" "$ROOT/backup/before-manager-update.json.new" "$ROOT/restore-status" /tmp/xray-smart-copy-in /tmp/xray-smart-copy-out /tmp/xray-smart-diagnostic.txt
    rm -rf "$ROOT/.restore-done" "$ROOT/.restore-prep"
    echo 'Настройки сброшены.'
}

if [ -d /tmp/xray-smart-manager-update.lock ] && [ "${XRAY_SMART_UPDATER:-0}" != 1 ]; then
    echo 'Идёт обновление менеджера.'; exit 1
fi
for lock in /tmp/xray-smart-update.lock /tmp/xray-smart-restore.lock /tmp/xray-smart-core.lock; do
    [ ! -d "$lock" ] || { echo 'Дождись завершения текущей операции.'; exit 1; }
done
set_exclusions() {
    smart_storage_ready || { echo 'Не удалось проверить место или свободно менее 1 МиБ.';return 1; }
    tmp=''
    trap 'rm -rf "$tmp"' EXIT
    tmp=$(mktemp -d /tmp/xray-smart-exclusions.XXXXXX) || { echo 'Нет места в /tmp.';return 1; }
    if ! ucode "$SYSTEM/devices.uc" validate "$1" "$tmp/new" 2>"$tmp/error";then
        reason=$(grep -Eo 'Неверный список устройств|До 64 исключений|Неверное устройство|Проверь адрес VPN|Неверный срок|Нужен MAC, IPv4 или IPv4/CIDR|Неверный IP|Нет места|Имя содержит непечатаемые символы' "$tmp/error" | head -1)
        echo "${reason:-Не удалось проверить список исключений в devices.uc.}"
        return 1
    fi
    cp "$ROOT/exclusions.json" "$tmp/old" || { echo 'Не удалось прочитать старые исключения.';return 1; }
    # Device changes need only the existing endpoint rules. VPN changes require fresh DNS.
    devices_only=0
    if jq -e --slurpfile old "$tmp/old" 'def vpn:map(select(.id|startswith("vpn:"))|[.id,.until])|sort; vpn==($old[0]|vpn)' "$tmp/new" >/dev/null;then
        devices_only=1
    fi
    smart_fw_lock || { echo 'Занята запись правил LAN. Прежние исключения сохранены.';return 1; }
    trap 'smart_fw_unlock;rm -rf "$tmp"' EXIT
    trap 'exit 1' HUP INT TERM
    cp "$tmp/new" "$ROOT/exclusions.json.new" && mv -f "$ROOT/exclusions.json.new" "$ROOT/exclusions.json" || {
        rm -f "$ROOT/exclusions.json.new";echo 'Не удалось записать список исключений.';return 1
    }
    if [ ! -f "$ROOT/enabled" ];then
        echo 'Сохранено. Исключения применятся при включении службы.'
        return 0
    fi
    if ! nft list chain ip xray_smart lan >/dev/null 2>&1 && ! nft list chain ip6 xray_smart lan >/dev/null 2>&1;then
        rm -f /tmp/xray-smart-exclusions-active /tmp/xray-smart-sub-fw /tmp/xray-smart-health-next
        echo 'Сохранено. Перехват сейчас выключен, правила применятся при его запуске.'
        return 0
    fi
    if ! XRAY_FW_OWNER=$$ XRAY_EXCLUSIONS_ONLY=$devices_only XRAY_APPLY_EXCLUSIONS=1 sh "$FW" > "$tmp/fw" 2>&1;then
        cp "$tmp/old" "$ROOT/exclusions.json.new" && mv -f "$ROOT/exclusions.json.new" "$ROOT/exclusions.json" || {
            echo 'Ошибка применения и возврата списка. Проверь свободное место.';return 1
        }
        rm -f /tmp/xray-smart-exclusions-active /tmp/xray-smart-sub-fw /tmp/xray-smart-health-next
        reason=$(sed -n 's/^XS_FW: //p' "$tmp/fw" | tail -1)
        echo "${reason:-Ошибка настройки перехвата LAN.} Прежний список восстановлен."
        return 1
    fi
    echo 'Исключения применены. Переподключи уже открытые соединения.'
}

set_health_settings() {
    candidate=$(mktemp /tmp/xray-smart-health-settings.XXXXXX)
    ucode "$SYSTEM/health-settings.uc" validate "$1" "$candidate" || { rm -f "$candidate";return 1; }
    mv "$candidate" "$ROOT/health-settings.json"
    rm -f /tmp/xray-smart-health-next /tmp/xray-smart-reserve-last /tmp/xray-smart-better-node
    echo 'Интервалы и устойчивость переключения сохранены. Перезапуск ядра не нужен.'
}
case "${1:-}" in
    set-exclusions) set_exclusions "$2" ;;
    set-dns)
        jq -ce 'select(type=="object" and (.mode=="custom" or .mode=="default" or .mode=="profile"))' "$2" > "$ROOT/dns.json.new" || { rm -f "$ROOT/dns.json.new";exit 1; }
        trap 'rm -f "$ROOT/dns.json.new"' EXIT
        export XRAY_DNS_FILE="$ROOT/dns.json.new"
        if [ -s "$LINKS" ];then
            if ! sh "$INSTALLER" render "$LINKS" >/dev/null 2>&1;then
                echo 'DNS отклонён. Проверь адреса серверов, формат DNS профиля и наличие DAT. Старые настройки сохранены.'
                exit 1
            fi
        else
            XS_DNS="$(cat "$XRAY_DNS_FILE")" jq -n --argjson profile '[[]]' --argjson count 0 -f "$SYSTEM/profile.jq" >/dev/null || { echo 'Проверь DNS-серверы.';exit 1; }
        fi
        mv "$XRAY_DNS_FILE" "$ROOT/dns.json"
        if [ -f "$ROOT/enabled" ] && smart_running;then
            rm -f /tmp/xray-smart-exclusions-active
            XRAY_HEALTH_FORCE=1 sh "$SYSTEM/health.sh" >/dev/null 2>&1 || { echo 'DNS сохранён. Проверь состояние перехвата LAN.';exit 1; }
        fi
        echo 'Настройки DNS сохранены.' ;;
    set-health-settings) set_health_settings "$2" ;;
    select-link) case "${2:-}" in [1-9]|[1-5][0-9]|6[0-4]) XRAY_SELECT=$2 XRAY_HEALTH_FORCE=1 sh "$SYSTEM/health.sh" ;; *) exit 2 ;; esac ;;
    switch-link) XRAY_MANUAL=1 sh "$SYSTEM/health.sh" ;;
    manager-check) sh "$SYSTEM/github-update.sh" manual ;;
    dat-check) XRAY_DAT_CHECK=1 XRAY_DAT_BUTTON=1 sh "$SYSTEM/geo-update.sh" ;;
    import-backup) [ "$#" -eq 2 ] || exit 2; sh "$SYSTEM/backup.sh" restore "$2"
        if [ -f "$ROOT/enabled" ];then
            XRAY_HEALTH_FORCE=1 sh "$INSTALLER" check-nodes || echo 'Проверка узлов будет повторена в фоне.'
        fi ;;
    enable) enable ;;
    disable) disable ;;
    restart) restart ;;
    diagnose) sh "$SYSTEM/diagnostics.sh" "$1" ;;
    set-link) set_link_file "$2" "$3" ;;
    add-link) add_link_file "$2" ;;
    delete-link) delete_link "$2" ;;
    set-categories|set-routes) set_categories "$2" ;;
    reset-settings) reset_settings ;;
    core-check) sh "$SYSTEM/core.sh" check ;;
    core-update) sh "$SYSTEM/core.sh" update ;;
    update-geo) XRAY_DAT_BUTTON=1 sh "$SYSTEM/geo-update.sh" ;;
    uninstall) sh "$INSTALLER" uninstall ;;
    *) exit 2 ;;
esac
XRAY_MENU
    chmod 700 /usr/libexec/xray-smart/actions.sh
}

# Restore a stock configuration only if the legacy service demonstrably owned
# the old file. A fresh installation leaves stock Xray configuration untouched.
finish_migration() {
    rm -f /usr/bin/xray-manager /etc/profile.d/xray-manager.sh
    stock=/etc/xray/config.json
    if [ -f "$ROOT/installed" ] && [ ! -e "$ROOT/separate-config" ] &&
       [ -f "$stock" ] && [ ! -L "$stock" ] &&
       jq -e '.api.tag=="smart-api" and .env.XRAY_LOCATION_ASSET=="/etc/xray-smart/geo/" and any(.inbounds[]?;.tag=="probe-ru1")' "$stock" >/dev/null 2>&1; then
        if [ -s "$ROOT/backup/config.json" ]; then
            cp -p "$ROOT/backup/config.json" "$stock"
        elif [ -s "$stock.before-xray-only" ]; then
            cp -p "$stock.before-xray-only" "$stock"
        else
            rm -f "$stock"
        fi
    fi
    touch "$ROOT/separate-config"

}

install() {
    for other in passwall2 podkop; do
        if [ -x "/etc/init.d/$other" ] && /etc/init.d/"$other" running >/dev/null 2>&1; then
            fail "Активен $other. Отключи его перехват в LuCI перед установкой."
        fi
    done
    [ "$(id -u)" = 0 ] || fail 'Запусти от root на роутере.'
    for lock in /tmp/xray-smart-update.lock /tmp/xray-smart-restore.lock /tmp/xray-smart-core.lock; do
        [ ! -d "$lock" ] || fail 'Дождись текущего обновления или восстановления.'
    done
    progress '[5/6] Проверяю пакеты OpenWrt'
    pkg_setup
    mkdir -p "$ROOT" "$SYSTEM" /etc/profile.d
    if [ ! -e "$ROOT/installed" ]; then

        if [ -x /etc/init.d/xray ] && [ -f /etc/xray/config.json.before-xray-only ] &&
           grep -Fq 'procd_set_param command /usr/bin/xray run -c /etc/xray/config.json' /etc/init.d/xray &&
           grep -Fq 'procd_set_param respawn 3600 5 5' /etc/init.d/xray; then
            touch "$ROOT/created-xray-service"
        fi
        if [ -L /etc/rc.d/S98xray ] || [ -L /etc/rc.d/S99xray ]; then
            touch "$ROOT/previous-xray-enabled"
        fi
    fi
    if [ -d /tmp/xray-smart-manager-update.lock ] && [ "${XRAY_SMART_UPDATER:-0}" != 1 ]; then fail 'Дождись завершения обновления.'; fi
    remove_old_agent
    if [ -f "$SYSTEM/runtime.sh" ]; then . "$SYSTEM/runtime.sh"; if command -v smart_storage_ready >/dev/null; then smart_storage_ready || fail 'Освободи место перед обновлением.'; fi; fi
    progress '[6/6] Настраиваю компоненты Xray Smart и LuCI'
    install_components
    install_manager
    ensure_assets
    if [ "$0" != "$SYSTEM/installer.sh" ];then cp "$0" "$SYSTEM/installer.sh";chmod 700 "$SYSTEM/installer.sh";fi
    ensure_links
    migrate_service
    # Remove only the prior experimental Xray-only rules from older installations.
    uci -q delete firewall.xray_only || true
    nft delete table ip xray_only 2>/dev/null || true
    nft delete table ip6 xray_only 2>/dev/null || true
    ip rule del pref 166 2>/dev/null || true
    ip -6 rule del pref 166 2>/dev/null || true
    [ ! -s "$ROOT/links.txt" ] || render "$ROOT/links.txt" "$ROOT/routes.json"
    install_web
    install_fw
    install_cron
    if [ ! -s "$ROOT/links.txt" ]; then
        rm -f "$ROOT/enabled"
        finish_migration
        touch "$ROOT/installed"
        echo 'Готово. Открой LuCI → Службы → Xray Smart → Подключения. Добавь подписку или ключ и включи службу.'
        return 0
    fi
    touch "$ROOT/enabled"
    /etc/init.d/xray-smart enable
    XS_RELOAD=1 /etc/init.d/xray-smart restart
    . "$SYSTEM/runtime.sh"
    if ! smart_wait; then
        smart_detach
        fail 'Служба Xray Smart не запустилась. Проверь журналы в LuCI.'
    fi
    check_nodes || echo 'Проверка не завершена, повтор в фоне.'
    finish_migration
    touch "$ROOT/installed"
    echo 'Готово. Управление через Services → Xray Smart.'
}

# Keep one private snapshot independently of the installed updater version.
snapshot_settings() (
    set -eu
    umask 077
    dir=$ROOT/backup
    [ ! -L "$dir" ] || exit 1
    mkdir -p "$dir"
    chmod 700 "$dir"
    dest=$dir/before-manager-update.json
    [ ! -d "$dest" ] && [ ! -L "$dest" ] || exit 1
    [ -f "$ROOT/links.txt" ] || exit 1
    if [ ! -s "$ROOT/links.txt" ] && [ ! -f "$ROOT/enabled" ] && ! grep -q smart_import_files "$SYSTEM/backup.sh";then exit 0;fi
    tmp=$(mktemp -d /tmp/xray-smart-snapshot.XXXXXX)
    trap 'rm -rf "$tmp"; rm -f "$dest.new"' EXIT
    trap 'exit 1' HUP INT TERM
    rm -f "$dest.new"
    sh "$SYSTEM/backup.sh" export - internal > "$tmp/settings"
    jq -ce --arg version "$(cat "$ROOT/version")" '
      select(.format=="xray-smart-backup" and (.version==1 or .version==2 or .version==3)
        and (.links|type=="array" and length<=64) and (.settings.enabled==false or (.links|length)>0)
        and ((.routes // .categories)|type=="object")
        and (.settings.enabled|type=="boolean")) |
      .source_version=$version' "$tmp/settings" > "$dest.new"
    [ "$(wc -c < "$dest.new")" -le 2097152 ] || exit 1
    jq -e '.format=="xray-smart-backup"' "$dest.new" >/dev/null
    chmod 600 "$dest.new"
    mv -f "$dest.new" "$dest"
)

clear_previous_agent_default() (
    # v39 wrote its built-in default to metadata, even on untouched forms.
    [ "$(cat "$ROOT/version" 2>/dev/null)" = '20261222-v39' ] || exit 0
    [ -s "$SYSTEM/subscription.sh" ] || exit 0
    old_agent=$(awk -F '"' '/if length==0 then "/ {print $2;exit}' "$SYSTEM/subscription.sh")
    [ -n "$old_agent" ] || exit 0
    umask 077
    for file in "$ROOT/subscription.json" "$ROOT/saved-subscription.json"; do
        [ -s "$file" ] || continue
        if jq -e --arg old "$old_agent" '.userAgent==$old or .meta.userAgent==$old' "$file" >/dev/null; then
            tmp=$(mktemp "$ROOT/.agent.XXXXXX") || exit 1
            if ! jq -c --arg old "$old_agent" '
                if .userAgent==$old then del(.userAgent) else . end |
                if .meta.userAgent==$old then del(.meta.userAgent) else . end
            ' "$file" > "$tmp" || ! mv -f "$tmp" "$file"; then
                rm -f "$tmp"
                exit 1
            fi
        fi
    done
)

# Script-only updates must not stop Xray or touch the current interception state.
service_signature() {
    sha256sum /etc/init.d/xray-smart "$SYSTEM/log-watch.sh" "$CONF" 2>/dev/null || true
}
resume_service() {
    [ -f "$ROOT/enabled" ] || return 0
    . "$SYSTEM/runtime.sh"
    /etc/init.d/xray-smart enable
    if smart_running;then
        if [ "$old_service" = "$(service_signature)" ];then
            echo 'Конфигурация и служба не изменились. Xray продолжает работать.'
            return 0
        fi
        XS_RELOAD=1 /etc/init.d/xray-smart restart
    else
        /etc/init.d/xray-smart start
    fi
    smart_wait || fail 'Xray не запустился после обновления.'
    if check_nodes;then
        echo 'Проверка после обновления завершена.'
    elif [ "$?" = 75 ];then
        echo 'Проверка занята. Перехват не менялся, повтор в фоне.'
    else
        echo 'Проверка не завершена. Проверь состояние LAN в LuCI.'
    fi
}
repair_components() {
    [ "$(id -u)" = 0 ] || fail 'Запусти от root.'
    [ -f "$ROOT/installed" ] || fail 'Для первого запуска используй install.'
    [ ! -d /tmp/xray-smart-update.lock ] && [ ! -d /tmp/xray-smart-restore.lock ] && [ ! -d /tmp/xray-smart-core.lock ] || fail 'Дождись окончания текущего обновления или восстановления.'
    if [ -d /tmp/xray-smart-manager-update.lock ] && [ "${XRAY_SMART_UPDATER:-0}" != 1 ]; then fail 'Дождись завершения обновления.'; fi
    if [ "${XRAY_SMART_ROLLBACK:-0}" != 1 ] && [ "${XRAY_SNAPSHOT_DONE:-0}" != 1 ]; then
        sh "$0" snapshot 2>/dev/null || fail 'Не удалось сохранить автобэкап. Обновление остановлено.'
    fi
    remove_old_agent
    progress '[5/6] Проверяю пакеты OpenWrt'
    pkg_setup
    if [ -f "$SYSTEM/runtime.sh" ]; then . "$SYSTEM/runtime.sh"; if command -v smart_storage_ready >/dev/null; then smart_storage_ready || fail 'Освободи место перед обновлением.'; fi; fi
    progress '[6/6] Настраиваю компоненты Xray Smart и LuCI'
    old_service=$(service_signature)
    clear_previous_agent_default || fail 'Не удалось обновить настройки User-Agent.'
    install_components
    install_manager
    ensure_assets
    [ ! -f "$ROOT/enabled" ] || [ -s "$ROOT/links.txt" ] || fail "Нет ключей для включённой службы."
    ensure_links
    if [ "$0" != "$SYSTEM/installer.sh" ]; then cp "$0" "$SYSTEM/installer.sh"; fi
    chmod 700 "$SYSTEM/installer.sh"
    [ ! -s "$ROOT/links.txt" ] || render "$ROOT/links.txt" "$ROOT/routes.json" staged
    install_web
    if [ -f "$ROOT/separate-config" ];then install_service;else migrate_service;fi
    install_fw
    install_cron
    rm -f /tmp/xray-smart-exclusions-active /tmp/xray-smart-sub-fw /tmp/xray-smart-fw-time
    resume_service
    finish_migration
    echo 'Маршруты и служба Xray Smart обновлены.'
}

uninstall() {
    rm -f "$ROOT/enabled"
    nft delete table ip xray_smart 2>/dev/null || true
    nft delete table ip6 xray_smart 2>/dev/null || true
    nft delete table ip xray_only 2>/dev/null || true
    nft delete table ip6 xray_only 2>/dev/null || true
    ip rule del pref 167 fwmark 0x67 lookup 167 2>/dev/null || true
    ip -6 rule del pref 167 fwmark 0x67 lookup 167 2>/dev/null || true
    ip rule del pref 166 2>/dev/null || true
    ip -6 rule del pref 166 2>/dev/null || true
    uci -q delete firewall.xray_smart || true
    uci -q delete firewall.xray_only || true
    uci commit firewall
    /etc/init.d/xray-smart stop 2>/dev/null || true
    /etc/init.d/xray-smart disable 2>/dev/null || true
    if [ -f /etc/crontabs/root ]; then
        sed -i '/# xray-smart$/d' /etc/crontabs/root
        /etc/init.d/cron restart >/dev/null 2>&1 || true
    fi
    rm -f /usr/share/rpcd/ucode/xray-smart \
        /usr/share/rpcd/acl.d/xray-smart.json /usr/share/luci/menu.d/xray-smart.json \
        /www/luci-static/resources/view/xray-smart/status.js /tmp/luci-indexcache
    /etc/init.d/rpcd restart >/dev/null 2>&1 || true
    rm -f /www/luci-static/resources/view/xray-smart/status-*.js
    remove_old_agent
    rm -f /etc/init.d/xray-smart /etc/profile.d/xray-manager.sh /usr/bin/xray-manager
    /etc/init.d/xray stop 2>/dev/null || true
    /etc/init.d/xray disable 2>/dev/null || true

    if [ -f "$ROOT/created-xray-service" ]; then
        rm -f /etc/init.d/xray
    elif [ -f "$ROOT/previous-xray-enabled" ]; then
        /etc/init.d/xray enable
        /etc/init.d/xray restart || true
    fi
    # Keep a working DNS instead of restoring potentially broken old Podkop settings.
    /etc/init.d/firewall reload >/dev/null 2>&1 || true
    /etc/init.d/dnsmasq restart || true
    rm -f /tmp/xray-smart-daily /tmp/xray-smart-watchdog-*
    rm -f /tmp/xray-smart-copy-in /tmp/xray-smart-copy-out /tmp/xray-smart-watch /tmp/xray-smart-scan /tmp/xray-smart-core-version /tmp/xray-smart-fw-time
    rm -f /tmp/xray-smart-diagnostic.meta /tmp/xray-smart-diagnostic.txt /tmp/xray-smart-sub-preview /tmp/xray-smart-sub-report /tmp/xray-smart-sub-cooldown /tmp/xray-smart-sub-trace /tmp/xray-smart-dat-comparison /tmp/xray-smart-dat-phase /tmp/xray-smart-dat-memory /tmp/xray-smart-geo-message /tmp/xray-smart-github.json /tmp/xray-smart-pauses /tmp/xray-smart-sub-status /tmp/xray-smart-sub-list
    rm -rf "$ROOT" "$SYSTEM"
    echo 'Менеджер удалён; его конфигурация и правила откатаны. DNS проверка:'
    nslookup -type=A google.com 127.0.0.1 || true
}

install_or_update() (
    [ "$(id -u)" = 0 ] && [ -f "$0" ] || fail 'Нужен сохранённый файл установщика и права root.'
    lock=/tmp/xray-smart-manager-update.lock
    mkdir "$lock" 2>/dev/null || fail 'Установка уже выполняется.'
touch "$lock/owner.$$" || { rmdir "$lock"; exit 1; }
    work=''
    trap 'rm -rf "$work"; rm -f "$lock/owner.$$"; rmdir "$lock" 2>/dev/null || true' EXIT
    trap 'exit 1' INT TERM HUP
    for other in web-job update core restore; do
        [ ! -d "/tmp/xray-smart-$other.lock" ] || fail 'Дождись завершения текущей операции.'
    done
    export XRAY_SMART_UPDATER=1
    if [ ! -f "$ROOT/installed" ]; then
        [ ! -s "$ROOT/links.txt" ] || fail 'Обнаружены настройки незавершённой установки. Проверь состояние панели.'
        progress '[4/6] Первая установка Xray Smart'
        sh "$0" first-install
        return
    fi
    current=$(cat "$ROOT/release-sequence" 2>/dev/null || echo 0)
    case "$current" in ''|*[!0-9]*) fail 'Не удалось прочитать номер версии.';; esac
    target=$(awk '/^    echo [0-9]+ > "[$]ROOT\/release-sequence"/ {print $2; exit}' "$0")
    [ -n "$target" ] || fail 'Не найден номер сборки.'
    if [ "$current" -ge "$target" ]; then
        if [ "$current" = "$target" ]; then
            progress '[4/6] Уже установлена актуальная версия'
            progress '[5/6] Проверяю зависимости OpenWrt'
            pkg_setup
            progress '[6/6] Проверка завершена'
        fi
        echo 'Установлена эта или более новая версия. Открой LuCI → Службы → Xray Smart.'
        return 0
    fi
    progress '[4/6] Готовлю обновление и сохраняю настройки'
    work=$(mktemp -d /tmp/xray-smart-upgrade.XXXXXX)
    cp "$SYSTEM/installer.sh" "$work/previous.sh"
    sh "$0" snapshot 2>/dev/null || fail 'Не удалось сохранить автобэкап. Обновление остановлено.'
    if XRAY_SNAPSHOT_DONE=1 sh "$0" repair-components; then
        echo 'Обновление завершено.'
    else
        XRAY_SMART_ROLLBACK=1 sh "$work/previous.sh" repair-components || true
        fail 'Обновление не завершилось. Выполнена попытка отката.'
    fi
)

case "${1:-}" in
    install|update|'') install_or_update ;;
    first-install) [ ! -f "$ROOT/installed" ] && [ "${XRAY_SMART_UPDATER:-0}" = 1 ] || exit 1; install ;;
    snapshot) snapshot_settings ;;
    repair-components) repair_components ;;
    check-nodes) check_nodes "${2:-$ROOT/links.txt}" ;;
    validate-links) [ "$#" -eq 2 ] || fail 'Нужен файл VLESS-ссылок.'; validate_links "$2" ;;
    candidate) [ "$#" -ge 5 ] || exit 2; candidate "$2" "$3" "$4" "$5" "${6:-no}" ;;
    render) [ "$#" -ge 2 ] && [ "$#" -le 3 ] || fail 'Нужен файл ссылок.'; render "$2" "${3:-$ROOT/routes.json}" ;;
    uninstall) uninstall ;;
    *) exit 2 ;;
esac
