// Exercise LuCI bindings offline with a minimal DOM and synthetic RPC responses.
const fs=require('fs'), assert=require('assert'), path=require('path');
global.window=global;
global.confirm=()=>true;
class Element {
    constructor(tag){this.tag=tag;this.children=[];this.value='';this.classList={add(){}};}
    addEventListener(name,fn){this[name]=fn;}
    setAttribute(k,v){this[k]=v;}
    append(...items){this.children.push(...items);}
    appendChild(item){this.append(item);return item;}
    replaceChildren(...items){this.children=items;}
    get options(){return this.children;}
    get selectedIndex(){return this.children.findIndex(x=>x.value===this.value);}
    get childElementCount(){return this.children.length;}
    scrollIntoView(){}
    focus(){}
    remove(){this.hidden=true;}
    showModal(){this.open=true;}
}
global.document={createTextNode:v=>v,createElement:n=>new Element(n),body:new Element('body')};
global.E=(tag,attrs,children)=>{
    let el=new Element(tag);
    Object.assign(el,attrs);
    if(children!=null)el.append(...[].concat(children));
    return el;
};
const group={geosite:[],geoip:[],domains:[],ips:[]},calls=[],ticks={};
const state={subscription:true,intercept:true,enabled:true,running:true,nodes:[{index:1}],uptime:6543};
const db={status:state,subscription:{active:true,linked:true,name:'First',choices:[
    {name:'First',count:3},{name:'Second',count:2,entries:['A','B']},{name:'Third',count:1}]},
    devices:{clients:[],exclusions:[]},categories:{routes:{version:1,direct:group,proxy:group,block:group,fallback:'proxy'}},
    dnsSettings:{mode:'profile'},links:{revision:'list1',links:['sample#One','sample#Two']},core:{}};
global.rpc={declare:({method})=>async(...args)=>{
    calls.push([method,...args]);
    return JSON.parse(JSON.stringify(db[method]||{ok:true}));
}};
global.poll={add:(fn,t)=>ticks[t]=fn};
global.view={extend:v=>v};
const modal=document.body;
global.ui={hideModal:()=>modal.replaceChildren(),addNotification:()=>{},showModal:(title,nodes)=>modal.replaceChildren(title,...nodes)};
const app=new Function(fs.readFileSync(path.join(__dirname,'../src/web/status.js'),'utf8'))();
function visible(n){return n instanceof Element&&!n.hidden?[n,...n.children.flatMap(visible)]:[];}
function allText(n){return n instanceof Element?n.textContent||n.children.map(allText).join(''):n;}
const tick=()=>new Promise(r=>setImmediate(r));
async function run(){
    const root=app.render(await app.load());
    await tick();
    const get=(name)=>[...visible(root),...visible(modal)].find(n=>n.tag==='button'&&allText(n).includes(name));
    const find=c=>visible(root).find(n=>n.class===c);
    const click=async n=>{assert(n&&!n.disabled);n.click({currentTarget:n});await tick();};
    const scroll=find('xs-source-scroll');
    assert(scroll&&find('xs-source').children[1]===scroll);
    assert(!visible(scroll).includes(get('Ручные ключи')));
    assert(!visible(root).some(n=>n.tag==='canvas'));
    assert.equal(calls.find(c=>c[0]==='logRead')[1],'access');
    db.logRead={ok:true,data:Buffer.from('первая\nвторая\n').toString('base64')};
    await click(get('Ошибки ядра'));
    assert(allText(find('xs-tail')).includes('вторая'));
    await click(get('Управление'));
    assert.equal(calls.filter(c=>c[0]==='logRead').at(-1)[1],'manager');
    await click(find('xs-tail'));
    assert(get('Скачать показанное')&&get('Очистить журнал'));
    await click(get('Закрыть'));
    assert(!get('Маршрутизация'));
    assert.equal(visible(root).filter(n=>n.class==='xs-profile').length,3);
    await click(get('Third'));
    assert.equal(JSON.parse(calls.find(c=>c[0]==='subscriptionAction')[1]).name,'Third');
    await click(get('Second'));
    const entry=visible(root).filter(n=>n.tag==='select').at(-1);
    entry.value='B';entry.change();
    await click(get('Применить профиль'));
    assert.equal(JSON.parse(calls.filter(c=>c[0]==='subscriptionAction').at(-1)[1]).lanEntry,'B');
    await click(get('DNS'));
    let mode=visible(modal).find(n=>n.tag==='select');
    mode.value='custom';mode.onchange();
    visible(modal).find(n=>n.tag==='textarea').value='192.0.2.1';
    await click(get('Сохранить DNS'));
    assert.equal(JSON.parse(calls.find(c=>c[0]==='setDNS')[1]).mode,'custom');
    await click(get('Исключения'));
    const address=visible(modal).find(n=>n.placeholder==='MAC, IPv4/CIDR или VLESS');
    assert.equal(address.type,'text');assert.equal(address.autocomplete,'off');
    address.value='192.0.2.123/24';
    visible(modal).find(n=>n.placeholder==='Название устройства или подсети').value='Test';
    visible(modal).filter(n=>n.tag==='select').at(-1).value='0';
    await click(get('Исключить'));
    assert.equal(JSON.parse(calls.find(c=>c[0]==='setExclusions')[1])[0].id,'192.0.2.0/24');
    ui.hideModal();
    await click(get('Ручные ключи'));
    await click(get('Удалить'));await click(get('Отмена'));
    assert(!calls.some(c=>c[0]==='deleteLink'));
    await click(get('Удалить'));await click(get('Подтвердить'));
    assert.deepEqual(calls.find(c=>c[0]==='deleteLink'),['deleteLink',1,'list1']);
    await click(find('xs-more'));
    assert(calls.some(c=>c[0]==='healthSettings'));ui.hideModal();
    await click(find('xs-add'));
    assert(visible(root).some(n=>n.placeholder&&n.placeholder.includes('JSON Xray')));
    state.subscription=false;state.active_node=1;
    await ticks[10]();await click(get('Маршрутизация'));assert(get('Сохранить маршруты'));
    const footer=visible(find('xs-foot'));
    assert.equal(footer.filter(n=>n.tag==='button').length,0);
    assert(footer.some(n=>n.tag==='a'&&allText(n).includes('@mynameisvyach')));
    await click(get('Настройки'));
    assert(get('Журналы')&&get('Данные для диагностики'));
    assert.equal(visible(root).filter(n=>n.tag==='button'&&allText(n)==='Проверить').length,3);
    assert(get('Экспорт копии')&&get('Импорт копии')&&!get('Показать конфигурацию')&&!get('Конфигурация Xray'));
    state.job='Готово: diagnose';
    db.diagnosticReport={ok:true,report:'offline'};
    db.configuration={ok:true,configuration:{routing:{}}};
    await click(get('Данные для диагностики'));
    assert(get('Скачать отчёт для ИИ')&&!get('Скачать JSON'));
    const config=visible(modal).find(n=>n.tag==='details'&&allText(n).includes('Конфигурация Xray'));
    config.open=true;await config.toggle();
    assert(get('Скачать JSON'));ui.hideModal();delete state.job;
    assert(!get('Установить обновление'));
    // All install paths must work with native browser dialogs disabled.
    global.confirm=()=>false;
    state.github={available:true,digest:'a'.repeat(64),version:'example'};
    state.core_offer=true;state.dat_check='available';state.busy=true;
    await ticks[10]();assert(get('Установить обновление').disabled);
    state.busy=false;await ticks[10]();
    const updateRows=visible(root).filter(n=>n.class==='xs-update');
    const before=calls.length;
    for(const row of updateRows){
        const buttons=visible(row).filter(n=>n.tag==='button');
        await click(buttons[0]);
        await click(buttons[1]);await click(get('Отмена'));
        await click(buttons[1]);
        const accept=visible(modal).find(n=>n.tag==='button'&&allText(n)==='Установить');
        await click(accept);
    }
    assert.deepEqual(calls.slice(before).filter(c=>['upgrade','control'].includes(c[0])),[
        ['control','manager-check'],['upgrade',state.github.digest],['control','core-check'],
        ['control','core-update'],['control','dat-check'],['control','update-geo']]);
    await click(get('Установить обновление'));
    state.github.digest='b'.repeat(64);await ticks[10]();
    await click(visible(modal).find(n=>n.tag==='button'&&allText(n)==='Установить'));
    assert.equal(calls.filter(c=>c[0]==='upgrade').length,1);
    global.confirm=()=>true;
    await click(get('Главное'));await click(find('xs-power'));await click(get('Подтвердить'));
    assert(calls.some(c=>c[0]==='control'&&c[1]==='disable'));
    console.log('Dashboard actions OK');
}
run().catch(e=>{console.error(e);process.exitCode=1;});
