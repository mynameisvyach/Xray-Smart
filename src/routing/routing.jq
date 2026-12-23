# $routes, $nodes, $has_geo, $node_count and $assets are supplied by the renderer.
def target($action):
  if $action == "proxy" then
    if $node_count == 1 then {outboundTag:"proxy-ru01"} else {balancerTag:"auto-proxy"} end
  else {outboundTag:$action} end;
def rules_for($action):
  $routes[0][$action] as $g |
  if $routes[0].manualJSON!=true and $action == $routes[0].fallback and ($action=="proxy" or $routes[0].skipFallback==true) then []
  else
  ($g.domains + (if $has_geo then [$g.geosite[] | "geosite:" + .] else [] end)) as $domains |
  ($g.ips + (if $has_geo then [$g.geoip[] | "geoip:" + .] else [] end)) as $ips |
  (if ($domains|length)>0 then [{type:"field",domain:$domains} + target($action)] else [] end) +
  (if ($ips|length)>0 then [{type:"field",ip:$ips} + target($action)] else [] end) end;
.outbounds = [.outbounds[] | select(.tag=="direct")] + [{tag:"block",protocol:"blackhole",settings:{}}] + $nodes |
.env.XRAY_LOCATION_ASSET=$assets |
.stats={} |
.policy.system={statsOutboundUplink:true,statsOutboundDownlink:true} |
.api={tag:"smart-api",listen:"127.0.0.1:10085",services:["StatsService","RoutingService"]} |
.inbounds += [range(1;$node_count+1) | {tag:("probe-ru"+tostring),listen:"127.0.0.1",port:(10840+.),protocol:"socks",settings:{auth:"noauth",udp:false}}] |
.routing.domainStrategy="IPOnDemand" |
.routing.rules = ([{type:"field",inboundTag:["bootstrap-dns"],outboundTag:"direct"}] + [range(1;$node_count+1) | {type:"field",inboundTag:[("probe-ru"+tostring)],outboundTag:("proxy-ru"+(("0"+tostring)[-2:]))}] +
  (if $routes[0].providerOnly then [] else rules_for("block") + rules_for("direct") + rules_for("proxy") +
  [{type:"field",network:"tcp,udp"} + target($routes[0].fallback // "direct")] end)) |
if $node_count == 1 then del(.routing.balancers,.observatory)
else .routing.balancers=[{tag:"auto-proxy",selector:["proxy-ru"],strategy:{type:"random"}}] | del(.observatory,.burstObservatory)
end
