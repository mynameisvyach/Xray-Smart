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
