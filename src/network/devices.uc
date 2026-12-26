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
