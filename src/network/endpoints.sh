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
