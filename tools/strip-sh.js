// Keep x..f_dc_2 (drop f_rest_*): the on-device viewer renders SH degree 0.
const fs = require('fs');
const [inp, out] = process.argv.slice(2);
const buf = fs.readFileSync(inp);
const end = buf.indexOf('end_header\n') + 11;
const head = buf.subarray(0, end).toString().split('\n');
const props = head.filter(l => l.startsWith('property')).map(l => l.split(' ')[2]);
const n = Number(head.find(l => l.startsWith('element vertex')).split(' ')[2]);
const keep = props.filter(p => !p.startsWith('f_rest'));
const idx = keep.map(p => props.indexOf(p));
const stride = props.length * 4, ostride = keep.length * 4;
const newHead = head.filter(l => !l.startsWith('property float f_rest')).join('\n');
const o = Buffer.alloc(Buffer.byteLength(newHead) + n * ostride);
let w = o.write(newHead);
for (let i = 0; i < n; i++) for (const k of idx) { buf.copy(o, w, end + i * stride + k * 4, end + i * stride + k * 4 + 4); w += 4; }
fs.writeFileSync(out, o);
console.log(`${n} splats, ${props.length} -> ${keep.length} props, ${(o.length / 1048576).toFixed(1)} MB`);
