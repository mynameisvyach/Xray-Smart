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
