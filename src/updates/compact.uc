// Sequential protobuf reader: regular file or FIFO, never stores the full DAT.
import { open, readfile, writefile } from 'fs';
if (length(ARGV) < 4 || length(ARGV) > 6) die('Invalid DAT arguments');
let sizes = {};
let budget = length(ARGV) >= 5 ? int(ARGV[4]) : 120000000;
let source = open(ARGV[0], 'r');
let target = open(ARGV[1], 'w', 0o600);
if (!source || !target) die('Cannot open geodata files');
let wanted = json(readfile(ARGV[2]));
if (type(wanted) != 'array' || length(wanted) > 512) die('Invalid categories');
let names = {}, found = {}, available = [], position = 0, total = 0;
for (let code in wanted) {
    if (type(code) != 'string' || !match(code, /^[A-Z0-9_!-]{1,80}$/)) die('Invalid category');
    names[code] = true;
}
function take(n) {
    let s = source.read(n);
    if (s == null) die('Read error');
    position += length(s);
    if (position > 120000000) die('DAT exceeds size limit');
    if (length(s) != n) die('Truncated protobuf');
    return s;
}
function varint() {
    let value = 0, factor = 1, raw = '';
    for (let i = 0; i < 8; i++) {
        let c = take(1); raw += c;
        let b = ord(c); value += (b % 128) * factor;
        if (b < 128) return {value:value,raw:raw};
        factor *= 128;
    }
    die('Invalid varint');
}
function put(s) {
    total += length(s);
    if (target.write(s) != length(s)) die('No space or write error');
}
while (true) {
    let field = source.read(1);
    if (field == '') break;
    if (field == null || ord(field) != 10) die('Invalid top-level field');
    position++;
    let size = varint();
    let end = position + size.value;
    if (size.value < 3 || end > 120000000 || ord(take(1)) != 10) die('Invalid category entry');
    let n = varint();
    if (n.value < 1 || n.value > 256 || position + n.value > end) die('Invalid category name length');
    let name = uc(take(n.value));
    if (match(name, /^[A-Z0-9_!-]{1,80}$/)) push(available,name);
    let keep = names[name];
    if (length(ARGV) == 6 && (keep || ARGV[1] == '/dev/null') && match(name, /^[A-Z0-9_!-]{1,80}$/))
        sizes[name] = 1 + length(size.raw) + size.value;
    if (keep) {
        if (found[name]) die('Duplicate category: '+name);
        found[name] = true;
        if (total + 1 + length(size.raw) + size.value > budget) die('DAT_BUDGET');
        put(field + size.raw + chr(10) + n.raw + name);
    }
    while (position < end) {
        let remaining = end-position;
        let chunk = take(remaining > 32768 ? 32768 : remaining);
        if (keep) put(chunk);
    }
}
if (!position) die('Empty DAT stream');
for (let code in wanted) if (!found[code]) die('Missing category: '+code);
if (!target.close()) die('Cannot close geodata');
source.close();
if (writefile(ARGV[3], available) == null) die('Cannot save category catalog');
if (length(ARGV) == 6 && writefile(ARGV[5], sizes) == null) die('Cannot save category catalog');
print('Extracted ',length(wanted),' categories, ',total,' bytes\n');
