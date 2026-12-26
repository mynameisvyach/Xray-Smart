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
    let result = system(['/bin/sh','-c','(umask 077; /bin/sh /usr/libexec/xray-smart/web-job.sh ' + action + suffix + ' >> /tmp/xray-smart-manager.log 2>&1) </dev/null >/dev/null 2>&1 &']);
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
const logpaths={access:'/tmp/xray-smart-access.log',errors:'/tmp/xray-smart-error.log',manager:root+'manager.log',action:'/tmp/xray-smart-web-action.log'};
function link_path(){
    let parked=access(root+'subscription.json')||length(parse(readfile(root+'profile.json')||'[]',[]))>0;
    return root+(parked?'manual-links.txt':'links.txt');
}
function link_revision(path){
    let st=stat(path);
    return st ? path+':'+st.inode+':'+st.size+':'+st.mtime : '';
}
function log_read(a) {
    let path=logpaths[a.kind];
    if (!path) return {ok:false,message:'Неизвестный журнал'};
    let st=stat(path);
    if (!st) return {ok:true,data:'',cursor:0,token:'',reset:false,more:false};
    let token=''+st.inode+':'+(readfile('/tmp/xray-smart-log-epoch-'+a.kind)||'0');
    let offset=a.cursor;
    let reset=(a.token!='' && a.token!=token) || offset>st.size;
    if (reset) offset=0;
    if (offset==-2) offset=st.size>3072?st.size-3072:0;
    if (offset<0) offset=st.size>65536?st.size-65536:0;
    let f=open(path,'r');
    if (!f || !f.seek(offset)) { if (f) f.close(); return {ok:false,message:'Не удалось прочитать журнал'}; }
    if (offset==st.size) { f.close(); return {ok:true,data:'',cursor:offset,token:token,reset:reset,more:false}; }
    let data=f.read(a.cursor==-2 ? 3072 : 16384); let cursor=f.tell(); f.close();
    if (data==null) return {ok:false,message:'Ошибка чтения журнала'};
    return {ok:true,data:b64enc(data),cursor:cursor,token:token,reset:reset,more:cursor<st.size};
}
function log_clear(kind) {
    let path=logpaths[kind];
    if (!path) return {ok:false,message:'Неизвестный журнал'};
    // Truncate in place: an active writer keeps its file descriptor.
    let f=open(path,'w',0o600);
    if (!f) return {ok:false,message:'Не удалось очистить журнал'};
    f.close();
    let marker='/tmp/xray-smart-log-epoch-'+kind;
    let epoch=int(readfile(marker)||'0')+1;
    writefile(marker,''+epoch);
    return {ok:true,message:'Журнал очищен'};
}
return {
 'xray-smart': {
    logRead:{args:{kind:'',cursor:0,token:''},call:function(req){return log_read(req.args);}},
    clearLog:{args:{kind:''},call:function(req){return log_clear(req.args.kind);}},
    healthSettings:{call:function(){return parse(readfile(root+'health-settings.json')||'{}',{});}},
    setDNS:{args:{data:''},call:function(req){let v=req.args.data;if(type(v)!='string'||length(v)>6144||type(parse(v,null))!='object')return {ok:false,message:'Проверь параметры DNS'};return queued('set-dns',v,null);}},
    setHealthSettings:{args:{data:''},call:function(req){let v=req.args.data;if(type(v)!='string'||length(v)>2048||type(parse(v,null))!='object')return {ok:false,message:'Неверные настройки проверок'};return queued('set-health-settings',v,null);}},
    devices:{call:function(){return parse(command('ucode /usr/libexec/xray-smart/devices.uc list')||'{}',{});}},
    setExclusions:{args:{data:''},call:function(req){let v=req.args.data;if(type(v)!='string'||length(v)>20000||type(parse(v,null))!='array')return {ok:false,message:'Неверные исключения'};return queued('set-exclusions',v,null);}},
    diagnosticReport:{call:function() { let text=readfile('/tmp/xray-smart-diagnostic.txt'); return text ? {ok:true,report:text} : {ok:false,message:'Сначала запусти диагностику.'}; }},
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
    logs:{call:function() {
        function tail(path) { return substr(command('tail -n 120 '+path)||'',-8000); }
        return {access:tail('/tmp/xray-smart-access.log'),errors:tail('/tmp/xray-smart-error.log'),
            manager:tail('/etc/xray-smart/manager.log')+'\nПоследняя операция:\n'+tail('/tmp/xray-smart-web-action.log')};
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
