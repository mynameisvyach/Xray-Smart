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
