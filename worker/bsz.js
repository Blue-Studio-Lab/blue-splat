// Blue Splat compact model (.bsz v1): ~17 bytes per splat before compression instead of ~248 in PLY.
// Header (40 bytes, little endian): "BSZ1", u32 N, f32 min[3], f32 max[3], f32 logScaleMin, f32 logScaleMax.
// Body = raw DEFLATE of: pos u16[3N] (quantised in the bounding box) | logScale u8[3N] |
// rot i8[4N] (unit quaternion w,x,y,z, w >= 0) | rgba u8[4N] (DC colour, sigmoid opacity).
// Splats with opacity < 0.02 are dropped. Same world frame as the PLY (ARKit metres, +Y up).
'use strict';
const fs = require('fs');
const zlib = require('zlib');
const crypto = require('crypto');

function readPly(file) {
  const buf = fs.readFileSync(file);
  const end = buf.indexOf('end_header\n') + 'end_header\n'.length;
  const head = buf.subarray(0, end).toString().split('\n');
  let n = 0; const props = [];
  for (const l of head) { const p = l.trim().split(/\s+/); if (p[0] === 'element' && p[1] === 'vertex') n = +p[2]; if (p[0] === 'property') props.push(p[2]); }
  const stride = props.length * 4, off = {}; props.forEach((nm, i) => { off[nm] = i * 4; });
  return { n, get: (i, k) => buf.readFloatLE(end + i * stride + off[k]) };
}

function packPly(plyFile, outFile) {
  const t0 = Date.now();
  const { n, get } = readPly(plyFile);
  const SH0 = 0.28209479177387814, sig = x => 1 / (1 + Math.exp(-x));
  const keep = [];
  for (let i = 0; i < n; i++) if (sig(get(i, 'opacity')) >= 0.02) keep.push(i);
  const N = keep.length;
  const min = [Infinity, Infinity, Infinity], max = [-Infinity, -Infinity, -Infinity];
  let smin = Infinity, smax = -Infinity;
  for (const i of keep) {
    ['x', 'y', 'z'].forEach((k, a) => { const v = get(i, k); if (v < min[a]) min[a] = v; if (v > max[a]) max[a] = v; });
    for (const k of ['scale_0', 'scale_1', 'scale_2']) { const v = get(i, k); if (v < smin) smin = v; if (v > smax) smax = v; }
  }
  const pos = Buffer.alloc(N * 6), scl = Buffer.alloc(N * 3), rot = Buffer.alloc(N * 4), col = Buffer.alloc(N * 4);
  const q = (v, a) => Math.round(((v - min[a]) / ((max[a] - min[a]) || 1)) * 65535);
  const c8 = v => Math.max(0, Math.min(255, Math.round(v * 255)));
  keep.forEach((i, j) => {
    pos.writeUInt16LE(q(get(i, 'x'), 0), j * 6); pos.writeUInt16LE(q(get(i, 'y'), 1), j * 6 + 2); pos.writeUInt16LE(q(get(i, 'z'), 2), j * 6 + 4);
    ['scale_0', 'scale_1', 'scale_2'].forEach((k, a) => { scl[j * 3 + a] = Math.round(((get(i, k) - smin) / ((smax - smin) || 1)) * 255); });
    let w = get(i, 'rot_0'), x = get(i, 'rot_1'), y = get(i, 'rot_2'), z = get(i, 'rot_3');
    const l = Math.hypot(w, x, y, z) || 1, s = w < 0 ? -1 : 1;
    [w, x, y, z].forEach((v, a) => rot.writeInt8(Math.max(-127, Math.min(127, Math.round(s * v / l * 127))), j * 4 + a));
    col[j * 4] = c8(0.5 + SH0 * get(i, 'f_dc_0')); col[j * 4 + 1] = c8(0.5 + SH0 * get(i, 'f_dc_1'));
    col[j * 4 + 2] = c8(0.5 + SH0 * get(i, 'f_dc_2')); col[j * 4 + 3] = c8(sig(get(i, 'opacity')));
  });
  const head = Buffer.alloc(40);
  head.write('BSZ1', 0, 'ascii'); head.writeUInt32LE(N, 4);
  min.forEach((v, a) => head.writeFloatLE(v, 8 + a * 4)); max.forEach((v, a) => head.writeFloatLE(v, 20 + a * 4));
  head.writeFloatLE(smin, 32); head.writeFloatLE(smax, 36);
  const body = zlib.deflateRawSync(Buffer.concat([pos, scl, rot, col]), { level: 6 });
  const out = Buffer.concat([head, body]);
  fs.writeFileSync(outFile, out);
  return { splats: N, bytes: out.length, plyBytes: fs.statSync(plyFile).size, sha256: crypto.createHash('sha256').update(out).digest('hex'), packMs: Date.now() - t0 };
}

module.exports = { packPly };
if (require.main === module) console.log(packPly(process.argv[2], process.argv[3]));
