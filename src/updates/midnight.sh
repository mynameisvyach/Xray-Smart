#!/bin/sh
umask 077
SYSTEM=/usr/libexec/xray-smart
sh "$SYSTEM/github-update.sh" daily
sh "$SYSTEM/core.sh" check
[ ! -s /etc/xray-smart/links.txt ] || sh "$SYSTEM/geo-update.sh"
