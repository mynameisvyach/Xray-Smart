'use strict';
'require view';
'require rpc';
'require poll';
'require ui';
var UI_VERSION='v1.0.0';
var call = function(method, params) { return rpc.declare({object:'xray-smart',method:method,params:params||[]}); };
var statusCall=call('status',['detail']), routesCall=call('categories'), linksCall=call('links');
var selectLink=call('selectLink',['index']), controlCall=call('control',['action']), setLink=call('setLink',['index','link']), addLink=call('addLink',['link']), deleteLink=call('deleteLink',['index','expected']);
var saveRoutes=call('setCategories',['data']), getCopy=call('exportBackup',['offset','token']), putCopy=call('importBackup',['data','offset','token','more']), configCall=call('configuration');
var devicesCall=call('devices'),setExclusions=call('setExclusions',['data']);
var setDNS=call('setDNS',['data']),dnsSettings=call('dnsSettings');
var healthSettings=call('healthSettings'),setHealthSettings=call('setHealthSettings',['data']);
var diagnosticReport=call('diagnosticReport',[]);
var logReadRPC=call('logRead',['kind','cursor','token']), clearLog=call('clearLog',['kind']);
function logRead(a){return logReadRPC(a.kind,a.cursor,a.token);}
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
        }catch(e){failure='Не удалось подтвердить запуск. Проверь журнал управления. '+String(e);}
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
                accept.disabled=true;ui.hideModal();
                if(btn.hidden||btn.disabled||latest.busy||updatePending||(i===0&&digest!==(latest.github||{}).digest)){
                    notify({ok:false,message:'Состояние изменилось. Проверь доступность обновления ещё раз.'});return;
                }
                sendUpdate(installActions[i],digest);
            }},'Установить');
            ui.showModal('Обновление · '+components[i],[E('p',{},document.createTextNode(note)),
                E('div',{class:'right'},[E('button',{type:'button',class:'btn',click:ui.hideModal},'Отмена'),document.createTextNode(' '),accept])]);
        }},'Установить обновление');
        return btn;
    }
    var installUpdate=installButton(0),coreInstall=installButton(1),datInstall=installButton(2);
    var checks=['manager-check','core-check','dat-check'].map(function(action){
        return E('button',{type:'button',class:'btn cbi-button',click:function(){sendUpdate(action);}},'Проверить');
    });
    function updateRow(title,i,info,action){
        checks[i].title='Проверить '+title; action.title='Обновить '+title;
        return E('div',{class:'xs-update'},[E('div',{},[E('strong',{},title),checks[i]]),info,action]);
    }
    var switcher=button('Переключить VLESS ключ','switch-link'),latest={};
    switcher.classList.add('cbi-button-action');
    var selectButtons={},metrics={},reloadAfter=false,wasBusy=false,afterAction=null;
    function openHealthSettings(){
        healthSettings().then(function(saved){
            var fields={},definitions=[['pause_minutes','Пауза после ручной смены, минут',30,1,1440],['active_interval','Активный узел, секунд',15,5,300],['reserve_interval','Резервные узлы, секунд',60,15,3600],['switch_cooldown','Пауза между сменами ради пинга, секунд',300,0,3600],['improvement_percent','Улучшение не менее, %',30,10,90],['improvement_ms','Улучшение не менее, мс',100,20,2000],['stable_rounds','Последовательных подтверждений',3,2,10]];
            var rows=definitions.map(function(d){var input=E('input',{type:'number',min:d[3],max:d[4],value:saved[d[0]]==null?d[2]:saved[d[0]],style:'width:110px'});fields[d[0]]=input;return E('label',{style:'display:flex;justify-content:space-between;gap:15px;margin:10px 0'},[d[1],input]);});
            rows.unshift(E('p',{},'При отказе активного узла резервные проверяются сразу. Ограничения смены ради меньшего пинга на аварийное переключение не действуют.'));
            rows.push(E('div',{style:'display:flex;gap:8px'},[E('button',{class:'btn',click:function(){ui.hideModal();}},'Отмена'),E('button',{class:'btn cbi-button-positive',click:function(){var settings={};definitions.forEach(function(d){settings[d[0]]=Number(fields[d[0]].value);});result(setHealthSettings(JSON.stringify(settings)));ui.hideModal();}},'Сохранить')]));
            ui.showModal('Проверки и переключение узлов',rows);
        });
    }
    var fullLog;
    function openLog(kind,title){
        var box=E('pre',{tabindex:0,style:'height:55vh;overflow:auto;white-space:pre-wrap;overflow-wrap:anywhere;border:1px solid #8885;padding:12px;font:13px monospace'});
        fullLog=box;
        var note=E('p',{},'Подключаю журнал…'),cursor=-1,token='',paused=false,closed=false,epoch=0;
        var decoder=new TextDecoder('utf-8'),chars=0;
        var pause=E('button',{class:'btn',click:function(){if(paused&&chars>2000000){box.replaceChildren();chars=0;}paused=!paused;pause.textContent=paused?'Продолжить':'Пауза';}},'Пауза');
        function reset(start){epoch++;cursor=start;token='';decoder=new TextDecoder('utf-8');box.replaceChildren();chars=0;}
        function tick(){
            if(closed||!box.isConnected){if(fullLog===box)fullLog=null;return;}
            if(paused||document.hidden){setTimeout(tick,1000);return;}
            var requestEpoch=epoch;
            logRead({kind:kind,cursor:cursor,token:token}).then(function(r){
                if(closed||requestEpoch!==epoch)return;
                if(!r.ok){note.textContent=r.message;return;}
                var selection=window.getSelection(),selecting=selection&&!selection.isCollapsed;
                var atBottom=box.scrollTop+box.clientHeight>=box.scrollHeight-25;
                if(r.reset){decoder=new TextDecoder('utf-8');box.appendChild(document.createTextNode('\n— Журнал очищен или заменён —\n'));}
                var raw=atob(r.data||''),bytes=new Uint8Array(raw.length);
                for(var i=0;i<raw.length;i++)bytes[i]=raw.charCodeAt(i);
                var text=decoder.decode(bytes,{stream:true});
                if(text){box.appendChild(document.createTextNode(text));chars+=text.length;}
                cursor=r.cursor;token=r.token;
                if(atBottom&&!selecting&&!paused)box.scrollTop=box.scrollHeight;
                note.textContent='Новые строки добавляются автоматически. Прокрутка вверх и выделение текста сохраняются.';
                // Keep existing text/selection intact instead of silently dropping old lines.
                if(chars>2000000){paused=true;pause.textContent='Продолжить';note.textContent='Окно заполнено. Скачай текст перед продолжением. При возобновлении окно очистится.';}
            }).catch(function(e){note.textContent='Связь прервана, повторяю: '+e;}).finally(function(){if(!closed)setTimeout(tick,1000);});
        }
        ui.showModal(title,[note,box,E('div',{style:'display:flex;gap:8px;flex-wrap:wrap'},[
            pause,
            E('button',{class:'btn',click:function(){reset(0);}},'Показать с начала'),
            E('button',{class:'btn',click:function(){box.scrollTop=box.scrollHeight;}},'К последним строкам'),
            E('button',{class:'btn',click:function(){download('xray-'+kind+'.log',box.textContent);}},'Скачать показанное'),
            E('button',{class:'btn cbi-button-negative',click:async function(){
                if(!await ask('Удалить содержимое журнала «'+title+'»?'))return;
                var wasPaused=paused;paused=true;epoch++;
                clearLog(kind).then(function(r){if(r.ok)reset(0);else notify(r);}).finally(function(){paused=wasPaused;});
            }},'Очистить журнал'),
            E('button',{class:'btn',click:function(){closed=true;fullLog=null;ui.hideModal();readPreview();}},'Закрыть')
        ])]);
        tick();
    }
    // A native dialog preserves an already open LuCI log or key editor underneath it.
    function ask(text){
        return new Promise(function(resolve){
            var box=E('dialog',{class:'xs xs-dialog',style:'width:min(420px,92vw);border:1px solid #405064;margin:auto;max-height:85vh;overflow:auto'});
            function finish(ok){box.remove();resolve(ok);}
            box.append(E('strong',{},'Подтверждение'),E('p',{},document.createTextNode(text)),
                E('div',{class:'xs-row'},[
                    E('button',{type:'button',class:'btn',click:function(){finish(false);}},'Отмена'),
                    E('button',{type:'button',class:'btn cbi-button-action',click:function(){finish(true);}},'Подтвердить')
                ]));
            box.addEventListener('cancel',function(e){e.preventDefault();finish(false);});
            document.body.appendChild(box);
            if(typeof box.showModal==='function')box.showModal();
            else{box.setAttribute('open','');box.setAttribute('style','position:fixed;inset:0;z-index:100000;margin:auto;width:min(420px,92vw);height:fit-content');}
        });
    }
    function logButton(kind,title){return E('button',{class:'btn cbi-button',style:'margin:0 8px 8px 0',click:function(){openLog(kind,title);}},title);}
    function result(p,refreshData){return p.then(function(r){if(!r.ok)notify(r);if(r.ok){reloadAfter=refreshData;wasBusy=true;}else{afterAction=null;}return refresh();}).catch(function(e){notify({ok:false,message:String(e)});});}
    function button(label,action,confirmation){return E('button',{class:'btn cbi-button',click:async function(){if(latest.busy)return;if(!confirmation||await ask(confirmation)){afterAction=action;result(controlCall(action),action==='reset-settings');}}},label);}
    function setStatus(s){
        latest=s;statusOffline=false;
        switcher.hidden=!!s.subscription||!!s.manualJSON;
        if(routeHelp){
            routeHelp.textContent=s.manualJSON?'Сначала все явные правила BLOCK → DIRECT → PROXY, затем правила JSON. Если ничего не совпало, действует общий выбор.':'Правила общего блока сохраняются, но после применения работают только два других блока. Порядок проверки оставшихся правил — BLOCK → DIRECT → PROXY. Нажми ×, чтобы освободить пункт.';
            routeFooter.textContent=s.manualJSON?'PROXY использует первую непустую группу JSON или первый VLESS.':'При отказе всех узлов LAN переходит на прямой доступ, включая заблокированные адреса.';
            if(updateCounts&&routeHelp.mixed!==!!s.manualJSON){routeHelp.mixed=!!s.manualJSON;updateCounts();}
        }
        if(tabs&&tabs[1]){
            tabs[1].btn.hidden=!!s.subscription;
            if(s.subscription&&!tabs[1].panel.hidden)activate(0);
        }

        var gh=s.github||{};
        githubText.textContent=(gh.message||'Проверка GitHub в 03:00 МСК')+(gh.checked?' · '+new Date(gh.checked).toLocaleString('ru-RU'):'');
        versions.textContent='Smart '+UI_VERSION+'   ·   '+((s.core||'Xray').split(' (')[0]);
        updateControls(s);
        coreInstall.textContent=s.core_repair?'Восстановить пакет':'Установить обновление';
        coreInfo.textContent=s.core_repair?'После отката требуется сверка с apk':s.core_offer?'Есть обновление':s.core_checked?'Обновлений нет':'Проверка в 03:00 МСК';
        datInfo.textContent=s.dat_phase || (s.dat_check==='available'?((s.nodes||[]).length?'Есть изменения':'Добавь ключ для установки'):s.dat_check==='current'?'Базы актуальны':'Автообновление в 03:00 МСК')+(s.last_update?' · '+s.last_update:'');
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
        notice.textContent=[s.nodes&&!s.nodes.length?'Добавь ключ или подписку на главной, затем включи службу и обнови DAT.':'',s.lan==='held'?'Правила LAN ещё активны, но работа службы не подтверждена. Связь может прерываться.':s.lan==='partial'?'Не хватает правил перехвата LAN. Если предупреждение не исчезнет, запусти диагностику.':s.enabled&&!s.intercept?'LAN работает напрямую. Правила Xray сейчас не действуют.':'',s.routes_pending?'Часть правил ожидает DAT. Обнови базы для применения всех категорий.':''].filter(Boolean).join(' ');
        notice.className='xs-alert';
        if(!s.busy&&s.job==='Готово: manager-update')job.textContent='Обновление завершено';
        if(!s.busy&&(s.job||'')==='Готово: core-update')job.textContent=s.core_update_message||s.job;
        if(s.manager_version&&s.manager_version!==UI_VERSION)job.textContent+=' · Версия панели '+UI_VERSION+' отличается от менеджера '+s.manager_version+'. Обнови страницу без кэша.';
        if(!s.subscription&&!s.manualJSON&&activeTab===0)(s.nodes||[]).forEach(function(n){if(metrics[n.index])metrics[n.index].textContent=(n.index===s.active_node?'Активен · ':'')+(n.pause?'Пауза ещё '+Math.ceil(n.pause/60)+' мин':'HTTPS · '+n.delay);});
        if(wasBusy&&!s.busy){
            var done=afterAction;afterAction=null;
            if((done==='add-link'||done==='sub-json')&&(s.job||'').startsWith('Готово:'))clearNewKey();
            if(done&&done.indexOf('sub-')===0){
                subLoad(done==='sub-list',done).then(function(){
                    if(done!=='sub-list'){
                        if((s.job||'').startsWith('Готово:')){subURL.value='';sourceURL='';}
                        loadManualLinks().then(function(v){renderLinks(v.links||[],v.revision);setStatus(latest);});
                    }
                });
            }
            if(done==='diagnose'&&(s.job||'').indexOf('Готово:')===0)showReport();

            if((done==='import-backup'||done==='reset-settings'||done==='manager-update')&&(s.job||'').indexOf('Готово:')===0){window.location.reload();return;}

            if(reloadAfter){
                var what=reloadAfter;reloadAfter=false;
                if((s.job||'').indexOf('Ошибка:')!==0){
                    if(what==='dns'){net=pendingDNS;dnsLabel();}
                    if(what==='routes')routesCall().then(renderRoutes);
                    else if(what==='links')loadManualLinks().then(function(v){renderLinks(v.links||[],v.revision);setStatus(latest);});
                }
            }
            if(deviceDirty){deviceDirty=false;renderDevices();}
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
        }).catch(function(e){if(request!==statusRequest)return;switcher.disabled=true;statusOffline=true;updateControls(latest);power.disabled=true;hero.setAttribute('data-on','false');heading.textContent='Нет связи';clockStart=0;job.textContent='Не удалось прочитать состояние: '+e;});}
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
        ui.showModal('Название ключа №'+index,[field,E('div',{class:'xs-row'},[
            E('button',{class:'btn cbi-button-action',click:function(){
                var name=field.value.trim();
                var updated=link.split('#')[0]+(name?'#'+encodeURIComponent(name):'');
                if(updated.length>2048){notify({ok:false,message:'Сократи название ключа.'});return;}
                ui.hideModal();
                result(setLink(index,updated),'links');
            }},'Сохранить название'),
            E('button',{class:'btn',click:ui.hideModal},'Отмена')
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
        var payload={action:action};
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
    var jsonBox=E('div',{class:'xs-key',hidden:true}),jsonText=E('textarea',{rows:2,placeholder:'Вставь vless://… или JSON Xray',autocomplete:'off',spellcheck:false,style:'width:100%;font-family:monospace'});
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
        jsonEntry.hidden=true;jsonEntry.value='';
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
        ui.showModal('Название ключа',[field,E('div',{class:'xs-row'},[
            E('button',{class:'btn cbi-button-action',click:function(){
                var name=field.value.trim();
                if(!name||name===item.name)return;
                ui.hideModal();sendJSON({action:'sub-json-rename',name:item.name,newName:name});
            }},'Сохранить название'),
            E('button',{class:'btn',click:ui.hideModal},'Отмена')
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
            afterAction='add-link';result(addLink(value),'links');return;
        }
        var obj;
        try{obj=parseJSONKey();}catch(e){notify({ok:false,message:'Вставь ссылку VLESS или один JSON Xray с массивом outbounds.'});return;}
        if(!name){
            var base=String(obj.remarks||obj.name||'JSON').trim().slice(0,86)||'JSON';
            name=base;
            for(var i=2;jsonKeys.some(function(k){return k.name===name;});i++)name=base+' '+i;
        }
        sendJSON({action:'sub-json',name:name,profile:obj,saveOnly:true,lanEntry:jsonEntry.value||''});
    }
    jsonBox.append(jsonText,E('div',{class:'xs-row'},[jsonName,jsonEntry,E('button',{class:'btn cbi-button-action',click:addManualKey},'+ Добавить')]));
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
        jsonBox.hidden=true;
        if(!manual&&!keep&&linked&&savedChoices.length)fillChoices(savedChoices,true);
        addSource.textContent=extracting?'Отмена':'+ Добавить';

        extract.hidden=!manual||extracting;
        manualSub.hidden=!manual;
        manualSub.disabled=!subActive&&(!jsonActive||!hasManual);
        manualSub.textContent=subActive?'Включить ручной режим':jsonActive?'Включить список VLESS':'Ручной режим включён';
        sourceForm.hidden=manual?!extracting:!!(linked&&savedChoices.length&&!keep);
        if(!manual)addSource.textContent=sourceForm.hidden?'+ Добавить':'Скрыть форму';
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
    var addSource=E('button',{class:'xs-add',click:function(){
        sourceScroll.scrollTop=0;
        if(sourceMode==='manual'){
            if(extracting){showSource('manual');return;}
            jsonBox.hidden=!jsonBox.hidden;
            if(!jsonBox.hidden)jsonText.focus();
        }else{
            sourceForm.hidden=!sourceForm.hidden;
            addSource.textContent=sourceForm.hidden?'+ Добавить':'Скрыть форму';
            mountInputs();
            if(!sourceForm.hidden)subURL.focus();
        }
    }},'+ Добавить');
    var more=E('button',{class:'xs-more',title:'Проверки и переключение узлов','aria-label':'Проверки и переключение узлов',click:openHealthSettings},'•••');
    sourceTools.append(sourceTabs,addSource,more);
    var sourceHead=E('div',{class:'xs-line xs-source-head'},[profileHeader,refreshSub]);
    subPane.setAttribute('class','xs-source');
    var sourceScroll=E('div',{class:'xs-source-scroll'},[sourceHead,subActions,sourceContainer,jsonBox,profileRows,manualContainer,subMessage]);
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
                if(!active)subRun('sub-apply');
            }},[E('span',{class:'xs-symbol'},document.createTextNode(icon)),E('strong',{},document.createTextNode(text)),
                E('small',{},x.issue||x.complex?'Подробнее':(x.count||0)+' VLESS'),E('span',{},active?'✓':'○')]);
            profileRows.appendChild(pick);
        });
    }
    sourceForm.appendChild(forgetSub);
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
            var keepManual=action==='sub-import'||(action&&action.indexOf('sub-json')===0);
            showSource(resetView?(subActive&&!keepManual?'subscription':'manual'):sourceMode,!resetView&&extracting,!resetView);
            overview(latest);
            if(showList&&!(latest.job||'').startsWith('Ошибка:')){
                fillChoices(v.options||[],!extracting&&!subURL.value.trim());
            }
        });
    }
    var fallbackSelect=E('select',{},[E('option',{value:'direct'},'Direct — напрямую'),E('option',{value:'proxy'},'Proxy — через VPN'),E('option',{value:'block'},'Block — блокировать')]);
    var routeHelp=E('p'),routeFooter=E('small'),updateCounts;
    var collect;
    function renderRoutes(info){
        var saved=info.routes||{}, kinds={geosite:'GeoSite',geoip:'GeoIP',domains:'Домены',ips:'IPv4 / CIDR'};
        var titles={proxy:'PROXY',direct:'DIRECT',block:'BLOCK'},owners={},cards={},active='geosite',duplicates=0;
        var bar=E('div',{class:'xs-row'}),board=E('div',{class:'xs-board'}),warning=E('small'),buttons={};
        fallbackSelect.value=saved.fallback||'direct';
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
            ui.showModal(titles[a]+' · '+kinds[k],[caption,field,list,E('button',{class:'btn cbi-button-action',click:function(){
                if(assign(a,k,geo?Array.from(chosen):field.value.split(/\r?\n/)))ui.hideModal();
            }},'Добавить'),E('button',{class:'btn',click:function(){ui.hideModal();}},'Отмена')]);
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
                c.items.replaceChildren();c.count.textContent=kinds[k]+' · '+arr.length+' / '+limit(k)+(a===fallbackSelect.value&&!latest.manualJSON?' · по умолчанию, правила пропускаются':'');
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
            var out={version:1,fallback:fallbackSelect.value,skipFallback:true};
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
    async function showReport(){
        try {
            var r=await diagnosticReport();
            if(!r.ok){notify(r);return;}
            var config=E('details',{},[E('summary',{},'Конфигурация Xray')]);
            var loaded=false;
            config.addEventListener('toggle',async function(){
                if(!config.open||loaded)return;
                loaded=true;
                var box=E('p',{},'Загрузка…');
                config.appendChild(box);
                try {
                    var c=await configCall();
                    if(!c.ok){box.textContent=c.message;return;}
                    var text=JSON.stringify({awaiting_dat:c.pending,configured_categories:c.configured_categories,xray:c.configuration},null,2);
                    box.textContent='Локальный просмотр. Здесь могут быть адреса серверов и правила. Полный текст в отчёт не включается.';
                    config.appendChild(E('textarea',{readonly:true,rows:16,style:'width:100%;font-family:monospace'},text));
                    config.appendChild(E('button',{class:'btn',click:function(){download('xray-smart-config-redacted.json',text);}},'Скачать JSON'));
                } catch(e){box.textContent='Не удалось загрузить конфигурацию.';}
            });
            ui.showModal('Данные для диагностики',[E('textarea',{readonly:true,rows:18,style:'width:100%;font-family:monospace'},r.report),config,
                E('button',{class:'btn',click:function(){download('xray-smart-diagnostic.log',r.report);}},'Скачать отчёт для ИИ'),
                E('button',{class:'btn',click:ui.hideModal},'Закрыть')]);
        }catch(e){notify({ok:false,message:String(e)});}
    }
    var deviceBox=E('div');
    function normalizeDevice(id){
        if(/^vless:\/\//i.test(id)){
            var url=new URL(id),kind=(url.searchParams.get('type')||'tcp').toLowerCase();
            var proto=['quic','kcp','mkcp','hysteria'].includes(kind)?'udp':'tcp';
            if(!url.username||!url.port||!/^[a-z0-9][a-z0-9.-]{0,252}$/i.test(url.hostname)||+url.port<1)throw Error();
            return 'vpn:'+proto+':'+url.hostname.toLowerCase()+':'+url.port;
        }
        if(id.includes('/')){
            var a=id.split('/'),ip=a[0].split('.'),n=Number(a[1]);
            if(a.length!==2||!/^\d+$/.test(a[1])||n>32||ip.length!==4||ip.some(function(v){return !/^\d{1,3}$/.test(v)||+v>255;}))throw Error();
            return ip.map(function(v,i){return Number(v)&(255<<Math.max(0,Math.min(8,8+8*i-n)));}).join('.')+'/'+n;
        }
        return id.toLowerCase();
    }
    var deviceDirty=false;function saveDevices(v){deviceDirty=true;return result(setExclusions(v));}
    function renderDevices(){devicesCall().then(function(v){
        clients=v.clients||[];clientCount.textContent=String(clients.length);
        var exclusions=v.exclusions||[];excludedCount.textContent=String(exclusions.filter(function(x){return !x.until||x.until>(v.now||Date.now()/1000);}).length);deviceBox.replaceChildren();
        var table=E('table',{class:'table',style:'width:100%;border-collapse:collapse'},[E('tr',{},['Имя','Адрес','MAC / транспорт','Срок','Действия'].map(function(t){return E('th',{style:'text-align:left;padding:10px'},t);}))]);
        exclusions.forEach(function(row){
            var c=(v.clients||[]).find(function(x){return x.mac===row.id||x.ip===row.id;})||{};
            var name=row.hostname||(row.label!==row.id?row.label:'')||c.hostname||c.label||'Без имени';
            var remaining=row.until?Math.max(0,Math.ceil((row.until-(v.now||Date.now()/1000))/60))+' мин':'постоянно';
            var actions=E('td',{},[E('button',{class:'btn',click:function(){var label=window.prompt('Имя только в Xray Smart (DHCP не меняется)',name==='Без имени'?'':name);if(label===null)return;row.hostname=label;row.label=label;saveDevices(JSON.stringify(exclusions));}},'Имя'),E('button',{class:'btn',click:function(){var minutes=window.prompt('Новый срок в минутах; 0 — постоянно','60');if(minutes===null)return;var n=Number(minutes);if(!Number.isInteger(n)||n<0||n>525600)return;row.until=n?Math.floor(Date.now()/1000)+n*60:0;saveDevices(JSON.stringify(exclusions));}},'Продлить'),E('button',{class:'btn',click:function(){saveDevices(JSON.stringify(exclusions.filter(function(x){return x!==row;})));}},'Снять')]);
            table.appendChild(E('tr',{},[name,c.ip||row.ip||(row.id.indexOf(':')<0?row.id:'—'),c.mac||row.mac||(row.id.indexOf(':')>=0?row.id:'—'),remaining].map(function(t){return E('td',{style:'padding:10px;border-bottom:1px solid #8883'},document.createTextNode(String(t)));}).concat([actions])));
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
        deviceBox.appendChild(E('div',{style:'display:flex;flex-wrap:wrap;gap:8px;margin-top:14px'},[select,address,alias,term,duration,' минут ',E('button',{class:'btn',click:function(){var id=address.value.trim()||select.value;if(!id)return;try{id=normalizeDevice(id);}catch(e){notify({ok:false,message:'Проверь адрес или ссылку VLESS.'});return;}if(id.startsWith('vpn:')){address.value='';if(!alias.value.trim())alias.value='VLESS';}if(!alias.value.trim()){notify({ok:false,message:'Укажите название устройства или подсети'});return;}var n=term.value==='0'?0:Number(duration.value);if(!Number.isInteger(n)||(term.value!=='0'&&n<1)||n>525600)return;var rows=exclusions.filter(function(x){return x.id!==id;});rows.push({id:id,hostname:alias.value.trim(),label:alias.value.trim(),until:n?Math.floor(Date.now()/1000)+n*60:0});saveDevices(JSON.stringify(rows));}},'Исключить')]));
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
    .xs .xs-update>div{display:flex;align-items:center;justify-content:space-between;gap:6px;flex-wrap:wrap}
    .xs .xs-update+.xs-update{padding-top:11px;border-top:1px solid #8794a430}
    .xs .xs-update p{font-size:12px;opacity:.8;margin:0 0 12px}
    .xs .xs-update>.btn{background:#08796f;color:white;border:0;width:100%}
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
    .xs-hero>strong{font-size:clamp(20px,2.4cqw,28px)}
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
    .xs-log-head,.xs-log-tabs{display:flex;align-items:center;gap:7px;flex-wrap:wrap}
    .xs-log-head{justify-content:space-between;margin-bottom:12px}
    .xs-log-head h3{padding:0}
    .xs-app .xs-log-tabs button{font-size:13px;border-radius:8px;padding:6px 9px;color:var(--muted)}
    .xs-app .xs-log-tabs button[aria-pressed=true]{color:var(--mint);background:#173932}
    .xs-app .xs-tail{display:block;width:100%;height:auto;text-align:left;background:#101720;border:1px solid var(--line);border-radius:11px;padding:10px 12px;overflow:hidden}
    .xs-tail span{display:block;white-space:pre;overflow:hidden;text-overflow:ellipsis;font:13px/21px monospace}
    .xs-tail small{font-size:12px;color:var(--mint);margin:7px 0 0}
    .xs-foot{font-size:13px;margin-top:18px}
    .xs-app .xs-setting,.xs-app .xs-update,.xs-client{border-top:1px solid var(--line);padding:14px 0}
    .xs-setting>div{flex:1 1 165px}.xs-setting .btn{margin:0!important}
    .xs-app .xs-danger .btn{background:#342126;color:#ff9997}
    .xs-app .xs-update p{margin:0;color:var(--muted)}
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
    var hero=E('section',{class:'xs-hero'},[
        E('div',{class:'xs-line'},[lanState,clock]),power,heading,sourceName,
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
        power.disabled=!!s.busy||(!s.enabled&&!(s.nodes||[]).length);
        power.title=s.enabled?'Выключить Xray Smart':'Включить Xray Smart';
        power.setAttribute('aria-label',power.title);power.setAttribute('aria-pressed',String(!!s.enabled));
        sourceName.textContent=s.subscription?connectionName(savedName,'Подписка'):s.manualJSON?activeJSONName||'Ручной JSON':s.active_node?nodeNames[s.active_node-1]||'Ключ № '+s.active_node:'Ручные ключи';
        routeName.textContent=s.subscription?'По подписке':s.manualJSON?'Свои правила и JSON':'Свои правила';
        if(s!==lastStatus){
            clockBase=Number(s.uptime);clockStart=s.running&&s.uptime!=null&&clockBase>=0?Date.now():0;
            tickClock();lastStatus=s;
        }

        if(more)more.hidden=sourceMode!=='manual';
        if(sourceMode!=='manual')switcher.hidden=true;
        if(sourceMode==='manual'&&extracting)switcher.hidden=true;
    }
    var lastStatus=null,clientCount=E('span'),excludedCount=E('span'),dnsValue=E('span'),clients=[];
    function dismiss(){ui.hideModal();}
    function dialog(name,contents){
        ui.showModal(name,[E('div',{class:'xs xs-dialog'},contents),E('button',{class:'btn',click:dismiss},'Закрыть')]);
    }
    function networkItem(title,value,click){
        return E('button',{class:'xs-item',click:click},[E('span',{},title),value,E('span',{},'›')]);
    }
    function showClients(){
        devicesCall().then(function(v){clients=v.clients||[];clientCount.textContent=String(clients.length);clientList();})
            .catch(function(){notify({ok:false,message:'Не удалось получить список DHCP.'});});
    }
    function clientList(){
        dialog('Устройства DHCP',clients.length?clients.map(function(c){
            return E('div',{class:'xs-line xs-client'},[E('strong',{},document.createTextNode(c.hostname||'Без имени')),E('span',{},document.createTextNode([c.ip,c.mac].join(' · ')))]);
        }):[E('p',{},'Нет записей DHCP.')]);
    }
    function showDevices(){
        dialog('Исключения',[E('p',{},'MAC действует для IPv4 и IPv6. Адрес или подсеть IPv4 — только для IPv4.'),deviceBox]);
        renderDevices();
    }
    function mountInputs(){
        sourceContainer.replaceChildren();manualContainer.replaceChildren();
        if(activeTab!==0||!sourceMode)return;
        if(!sourceForm.hidden)sourceContainer.appendChild(sourceForm);
        if(!links.hidden)manualContainer.appendChild(links);
    }
    function activate(n){
        if(n===1&&latest.subscription)return;
        activeTab=n;mountInputs();
        tabs.forEach(function(t,i){t.panel.hidden=i!==n;t.btn.setAttribute('aria-pressed',String(n===i));});
        if(!n)readPreview();
    }
    function tab(title,items){
        var i=tabs.length,panel=E('div',{},items),btn=E('button',{type:'button',click:function(){activate(i);}},title);
        tabs.push({panel:panel,btn:btn});nav.appendChild(btn);body.appendChild(panel);
    }
    function openLogs(){
        dialog('Журналы',[logButton('access','Подключения'),logButton('errors','Ошибки ядра'),logButton('manager','Управление')]);
    }
    var logs=E('button',{class:'btn',click:openLogs},'Журналы');
    function row(name,desc,btn){
        return E('div',{class:'xs-setting'},[E('div',{},[E('strong',{},name),E('small',{},desc)]),btn]);
    }
    var service=E('section',{},[E('h3',{},'Служба и диагностика'),
        row('Перезапуск службы','Связь может ненадолго прерваться',button('Перезапустить','restart')),
        row('Проверка службы','Отчёт и конфигурация Xray',button('Данные для диагностики','diagnose')),
        row('Журналы','Подключения, ошибки ядра и управление',logs)]);
    var updates=E('section',{},[E('h3',{},'Обновления'),updateRow('Xray Smart',0,githubText,installUpdate),
        updateRow('Ядро Xray',1,coreInfo,coreInstall),updateRow('Базы DAT',2,datInfo,datInstall),
        updateNote,E('small',{},'Фоновая проверка один раз в сутки в 03:00 МСК (00:00 UTC). Автоматически обновляются только базы DAT.')]);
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
    var logKind='access',logSerial=0,reading=false,logNames={access:'Подключения',errors:'Ошибки ядра',manager:'Управление'};
    var logTabs=E('div',{class:'xs-log-tabs'}),logButtons={};
    var tail=E('button',{class:'xs-tail',type:'button',click:function(){openLog(logKind,logNames[logKind]);}});
    function paintPreview(text){
        var rows=text.split(/\r?\n/).filter(Boolean).slice(-5);
        var lines=rows.map(function(line){return E('span',{},document.createTextNode(line.slice(0,512)));});
        lines.push(E('small',{},'Открыть журнал  ↗'));
        tail.replaceChildren(...lines);
    }
    function readPreview(){
        if(activeTab!==0||document.hidden||reading||(fullLog&&fullLog.isConnected))return Promise.resolve();
        var id=++logSerial;reading=true;
        return logRead({kind:logKind,cursor:-2,token:''}).then(function(r){
            if(id!==logSerial)return;
            if(!r.ok)throw Error();
            var raw=atob(r.data||'');
            var text=new TextDecoder().decode(Uint8Array.from(raw,function(c){return c.charCodeAt(0);}));
            paintPreview(text.trim()||'Записей пока нет');
        }).catch(function(){if(id===logSerial)paintPreview('Журнал недоступен');})
          .finally(function(){if(id===logSerial)reading=false;});
    }
    Object.keys(logNames).forEach(function(kind){
        logButtons[kind]=E('button',{type:'button','aria-pressed':String(kind===logKind),click:function(){
            logKind=kind;logSerial++;reading=false;
            Object.keys(logButtons).forEach(function(k){logButtons[k].setAttribute('aria-pressed',String(k===kind));});
            paintPreview('Загружаю…');readPreview();
        }},logNames[kind]);
        logTabs.appendChild(logButtons[kind]);
    });
    paintPreview('Загружаю…');
    var journal=E('section',{},[E('div',{class:'xs-log-head'},[E('h3',{},'Журналы'),logTabs]),tail]);
    var network=E('section',{class:'xs-net'},[E('h3',{},'Домашняя сеть'),
        networkItem('Устройства DHCP',clientCount,showClients),networkItem('Исключения',excludedCount,showDevices),networkItem('DNS',dnsValue,showDNS)]);
    tab('Главное',[E('div',{class:'xs-main'},[hero,subPane]),E('div',{class:'xs-bottom'},[journal,network])]);
    tab('Маршрутизация',[E('section',{},[
        E('div',{class:'xs-line'},[E('h3',{},'Маршрутизация'),E('label',{},['Если нет совпадений ',fallbackSelect])]),
        routeHelp,routeGrid,save,button('Обновить DAT','update-geo'),routeFooter])]);
    tab('Настройки',[E('div',{class:'xs-overview'},[service,updates,backups,danger])]);
    renderRoutes(data[1]);setStatus(data[0]);dnsLabel();activate(0);
    poll.add(readPreview,5);
    poll.add(refresh,10);
    poll.add(function(){if(!document.hidden&&activeTab===0)tickClock();return Promise.resolve();},1);
    subLoad(false).then(loadManualLinks).then(function(v){
        renderLinks(v.links||[],v.revision);setStatus(latest);
    }).catch(function(){subMessage.textContent='Нет доступа к подключениям. Проверь права LuCI и обнови страницу.';});
    return E('div',{class:'xs xs-app'},[css,E('div',{class:'xs-top'},[E('strong',{},'Xray Smart'),versions]),
        nav,notice,job,body,E('div',{class:'xs-foot'},[
        E('a',{href:'https://github.com/mynameisvyach/Xray-Smart',rel:'noreferrer noopener',target:'_blank'},'Xray Smart  ·  @mynameisvyach')])]);
 },handleSaveApply:null,handleSave:null,handleReset:null
});
