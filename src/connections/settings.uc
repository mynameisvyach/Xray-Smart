'use strict';
import {readfile,writefile} from 'fs';
let defaults={active_interval:15,reserve_interval:60,switch_cooldown:300,improvement_percent:30,improvement_ms:100,pause_minutes:30,stable_rounds:3};
let op=ARGV[0];
if(op=='defaults'){print(defaults);exit(0);}
let body=json(readfile(ARGV[1])||'{}');if(type(body)!='object')die('Нужен объект настроек');
let limits={active_interval:[5,300],reserve_interval:[15,3600],switch_cooldown:[0,3600],improvement_percent:[10,90],improvement_ms:[20,2000],pause_minutes:[1,1440],stable_rounds:[2,10]};
let result={};
for(let name,value in defaults){let v=body[name]??value;let r=limits[name];if(type(v)!='int'||v<r[0]||v>r[1])die('Неверное значение '+name);result[name]=v;}
if(result.reserve_interval<result.active_interval)die('Резервные узлы проверяются не чаще активного');
if(writefile(ARGV[2],result)==null)die('Не удалось сохранить');
