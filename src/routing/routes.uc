// Normalize routing settings. Regex belongs to ucode, not optional jq Oniguruma.
import { readfile, writefile } from 'fs';
if (length(ARGV) != 3 && !(length(ARGV) == 4 && ARGV[0] == 'categories' &&
    (ARGV[3] == '' || ARGV[3] == 'mixed')))
    die('Usage: routes.uc normalize|categories input output [mixed]');
let raw = readfile(ARGV[1]);
if (!raw || length(raw) > 32768) die('Маршруты пустые или больше 32 КБ');
let input = json(raw);
let empty = { geosite:[], geoip:[], domains:[], ips:[] };
if (type(input) != 'object') die('Нужен JSON-объект маршрутов');
// v1 category-only settings remain importable as proxy rules.
if (type(input.geosite) == 'array' && type(input.geoip) == 'array')
    input = { version:1, block:empty, direct:empty,
              proxy:{ geosite:input.geosite, geoip:input.geoip, domains:[], ips:[] } };
if (input.version != 1) die('Неизвестная версия маршрутов');
let fallback = input.fallback ?? 'direct';
if (index(['direct','proxy','block'], fallback) < 0) die('Неверный маршрут для трафика без совпадений');
let result = { version:1, fallback:fallback };
// Preserve older overlapping rules until the user saves the new layout.
if (input.skipFallback == true) result.skipFallback = true;
if (input.useLocalFallback == true) result.useLocalFallback = true;
let requested = { geosite:[], geoip:[] };
let assigned={domains:[],ips:[],geosite:[],geoip:[]};
for (let action in ['block','direct','proxy']) {
    let group = input[action];
    if (type(group) != 'object') die('Нет группы ' + action);
    result[action] = {};
    for (let kind in ['geosite','geoip','domains','ips']) {
        let list = group[kind];
        if (type(list) != 'array' || length(list) > (kind == 'geosite' || kind == 'geoip' ? 40 : 256))
            die('Неверный список ' + action + '.' + kind);
        let values = [];
        for (let value in list) {
            if (type(value) != 'string') die('Ожидалась строка в ' + action + '.' + kind);
            value = lc(trim(value));
            if (match(value, /[[:space:]]/)) die('Пробел или перенос строки внутри адреса/категории');
            if (kind == 'geosite' || kind == 'geoip') {
                if (!match(value, /^[a-z0-9_!-]{1,80}$/)) die('Неверная категория: ' + value);
                if (index(requested[kind], value) < 0) push(requested[kind], value);
            }
            else if (kind == 'domains') {
                if (substr(value,0,2) == '*.') value = substr(value,2);
                let domain = replace(value, /^(domain:|full:)/, '');
                if (length(domain) < 1 || length(domain) > 253 ||
                    !match(domain, /^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$/) || index(domain,'..') >= 0)
                    die('Неверный домен: ' + value + '. Вводи домен без https:// и пути');
                if (!match(value, /^(domain:|full:)/)) value = 'domain:' + domain;
            }
            else {
                let bits = split(value, '/');
                let octets = split(bits[0], '.');
                if (length(bits)>2 || length(octets)!=4) die('Нужен IPv4 или IPv4/CIDR: ' + value);
                for (let octet in octets)
                    if (!match(octet,/^(0|[1-9][0-9]{0,2})$/) || int(octet)>255)
                        die('Неверный IPv4: ' + value);
                if (length(bits)==2 && (!match(bits[1],/^(0|[1-9][0-9]?)$/) || int(bits[1])>32))
                    die('Неверная маска IPv4: ' + value);
            }
            if (index(assigned[kind],value)<0) {push(values,value);push(assigned[kind],value);}
        }
        result[action][kind] = values;
    }
}
if (length(requested.geosite)>100 || length(requested.geoip)>100)
    die('Можно выбрать не больше 100 разных категорий каждого вида');
// Do not modify the saved selection or backups.
if (ARGV[0] == 'categories' && ARGV[3] != 'mixed' && (fallback == 'proxy' || result.skipFallback)) {
    for (let kind in ['geosite','geoip'])
    {
        requested[kind] = [];
        for (let action in ['block','direct','proxy']) {
            if (action == fallback) continue;
            for (let code in result[action][kind]) push(requested[kind],code);
        }
    }
}
if (ARGV[0] != 'normalize' && ARGV[0] != 'categories') die('Неизвестная операция');
if (writefile(ARGV[2], ARGV[0]=='normalize' ? result : requested) == null) die('Не удалось записать маршруты');
