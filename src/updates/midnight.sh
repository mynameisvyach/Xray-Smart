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
