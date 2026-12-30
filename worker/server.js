#!/usr/bin/env node
// Blue Splat Mac worker: receives captures from the iPhone while they are being recorded,
// trains the quality model (same Brush engine as the phone) and returns a compact .bsz model.
// Listens on 127.0.0.1 unless BS_HOST is set; use your Tailscale address (WireGuard: direct path on the same network,
// encrypted tunnel elsewhere). Bearer token in worker/token.txt (created on first run, mode 600).
// Every file is verified with its sha256 before it is accepted; uploads are idempotent (resume).
'use strict';
const http = require('http');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const zlib = require('zlib');
const { spawn, execFileSync } = require('child_process');
const { packPly } = require('./bsz');

const ROOT = path.resolve(__dirname, '..');
const HOST = process.env.BS_HOST || '127.0.0.1';
const PORT = Number(process.env.BS_PORT || 4733);
const BRUSH = path.join(ROOT, 'vendor/brush/target/release/brush-cli');
// High resolution (2026-12-14). shDegree 0: the phone viewer and .bsz carry only the base colour;
// training SH3 and dropping the bands cost 2.1 dB as delivered (22.43 vs 24.01 dB, cap-20261211-0758).
// No pose refinement: it lowered held-out PSNR (-0.5..-0.9 dB) until eval aligns held-out poses.
// Steps curve (cap-0758, 960 px, as delivered): 7K 24.01 dB / 2.5 min · 20K 25.03 / 11.6 min · 30K 25.39 / ~31 min.
// Detail at full resolution (cap-20261214-1419, control views): 960/ARKit 60 % · 1920/ARKit 62 % · 960/COLMAP 63 %
// · 1920 + COLMAP-refined poses 68 %, SSIM 0.915 -> 0.935 (text on a sign becomes legible). Both are needed.
const RECIPE = { steps: 20000, res: 1920, maxSplats: 2500000, shDegree: 0, colmap: true };
const COLMAP_REFINE = path.join(ROOT, 'tools/colmap-refine.py');
const TOKEN_FILE = path.join(__dirname, 'token.txt');
if (!fs.existsSync(TOKEN_FILE)) fs.writeFileSync(TOKEN_FILE, crypto.randomBytes(24).toString('hex') + '\n', { mode: 0o600 });
const TOKEN = fs.readFileSync(TOKEN_FILE, 'utf8').trim();

const ID_RE = /^cap-[0-9]{8}-[0-9]{4,6}$/;
const FILE_RE = /^(images\/\d{5}\.jpg|depth\/\d{5}\.f16z|transforms(_val)?\.json|init\.plyz|room\.json|roomplan\.json|capture\.json|worldmap\.arworldmap)$/;
const capDir = id => path.join(ROOT, 'walks', id, 'ns');
const outDir = id => path.join(ROOT, 'runs', `${id}-mac`);
const jobs = new Map();   // id -> {state, started, total, error}
const queue = [];
let busy = false;

const log = (...a) => console.log(new Date().toISOString(), ...a);
const json = (res, code, obj) => { const b = JSON.stringify(obj); res.writeHead(code, { 'content-type': 'application/json', 'content-length': Buffer.byteLength(b) }); res.end(b); };

function status(id) {
  const j = jobs.get(id);
  const bsz = path.join(outDir(id), 'model.bsz');
  if (fs.existsSync(bsz) && (!j || j.state === 'ready')) {
    const meta = JSON.parse(fs.readFileSync(bsz + '.json', 'utf8'));
    return { state: 'ready', model: meta };
  }
  if (!j) return { state: fs.existsSync(capDir(id)) ? 'receiving' : 'unknown' };
  const out = { state: j.state, position: j.state === 'queued' ? queue.indexOf(id) + 1 : 0 };
  if (j.state === 'training') {
    const el = (Date.now() - j.started) / 1000;
    out.progress = Math.min(0.99, el / j.expected); out.etaSeconds = Math.max(0, Math.round(j.expected - el));
  }
  if (j.error) out.error = j.error;
  return out;
}

// Split generations: the phone's transforms.json + transforms_val.json are one unit. While a new pair is
// uploading the Mac keeps training from its snapshot; POST done promotes the new pair.
const splitStateFile = id => path.join(capDir(id), 'split-state.json');
function setSplitPending(id, pending) { fs.writeFileSync(splitStateFile(id), JSON.stringify({ pending, at: new Date().toISOString() })); }
function splitPending(id) { try { return JSON.parse(fs.readFileSync(splitStateFile(id), 'utf8')).pending; } catch { return false; } }
function promoteSplit(id) {
  if (!splitPending(id)) return;
  for (const f of ['transforms.phone.json', 'transforms_val.phone.json']) {
    const sp = path.join(capDir(id), f);
    if (fs.existsSync(sp)) fs.renameSync(sp, `${sp}.prev-${Date.now()}`);   // kept, never deleted
  }
  setSplitPending(id, false);
}

function prepareDataset(id) {
  if (splitPending(id) && !fs.existsSync(path.join(capDir(id), 'transforms.phone.json'))) throw new Error('upload in progress');
  // The phone holds 1 in 10 frames out. Half of those (5 % of the capture) stay out as CONTROL views
  // for the quality score; the rest go back into training. The phone's original split is kept in
  // *.phone.json so a reprocess starts from the same split (never from a merged file).
  const dir = capDir(id);
  const P = f => path.join(dir, f);
  if (!fs.existsSync(P('transforms.phone.json'))) {
    const val = fs.existsSync(P('transforms_val.json')) ? P('transforms_val.json') : P('transforms_val.json.held');
    const t0 = JSON.parse(fs.readFileSync(P('transforms.json'), 'utf8'));
    if (fs.existsSync(val)) {
      fs.copyFileSync(val, P('transforms_val.phone.json'));
      // an older worker merged the held-out frames into transforms.json: take them back out
      const held = new Set(JSON.parse(fs.readFileSync(val, 'utf8')).frames.map(f => f.file_path));
      t0.frames = t0.frames.filter(f => !held.has(f.file_path));
    }
    fs.writeFileSync(P('transforms.phone.json'), JSON.stringify(t0));
  }
  const t = JSON.parse(fs.readFileSync(P('transforms.phone.json'), 'utf8'));
  const v = fs.existsSync(P('transforms_val.phone.json')) ? JSON.parse(fs.readFileSync(P('transforms_val.phone.json'), 'utf8')) : { frames: [] };
  const control = v.frames.filter((_, i) => i % 2 === 0);
  t.frames = t.frames.concat(v.frames.filter((_, i) => i % 2 === 1));
  if (!fs.existsSync(P('init.ply'))) delete t.ply_file_path;
  const missing = t.frames.concat(control).filter(f => !fs.existsSync(path.join(dir, f.file_path)));
  if (missing.length) throw new Error(`${missing.length} images missing`);
  fs.writeFileSync(P('transforms.json'), JSON.stringify(t));
  if (control.length) fs.writeFileSync(P('transforms_val.json'), JSON.stringify({ ...v, ply_file_path: t.ply_file_path, frames: control }));
  else if (fs.existsSync(P('transforms_val.json'))) fs.renameSync(P('transforms_val.json'), P('transforms_val.json.unused'));
  return { train: t.frames.length, control: control.length };
}

// Quality gate: score the delivered model on the control views (tools/quality-score). Never fails the job.
function score(id, out, control, ds = capDir(id)) {
  if (!control) return { verdict: 'unscored', reason: 'no control views' };
  try {
    const q = path.join(out, 'quality.json');
    execFileSync(path.join(ROOT, 'tools/quality-score'), [path.join(out, `eval_${RECIPE.steps}`, 'images'), ds, q], { timeout: 300000 });
    const r = JSON.parse(fs.readFileSync(q, 'utf8'));
    return { verdict: r.verdict, psnr: +r.psnr.mean.toFixed(2), psnrP10: +r.psnr.p10.toFixed(2), ssim: +r.ssim.toFixed(3), views: r.views,
      weakZones: r.weakZones.slice(0, 5).map(z => ({ wall: z.wall, wallLength: z.wallLength, center: z.center, views: z.views.length })) };
  } catch (e) { return { verdict: 'unscored', reason: String(e.message || e).slice(0, 200) }; }
}

function runNext() {
  if (busy || !queue.length) return;
  const id = queue.shift(), j = jobs.get(id);
  busy = true;
  try {
    const split = prepareDataset(id), n = split.train;
    const out = outDir(id); fs.mkdirSync(out, { recursive: true });
    j.started = Date.now(); j.expected = (RECIPE.colmap ? (n + split.control) * 1.0 + 60 : 0) + RECIPE.steps * (RECIPE.res > 1200 ? 0.087 : 0.036) + 30;
    const train = ds => {
      j.state = 'training';
      log(id, `training ${n} frames on ${path.basename(ds)}`, RECIPE);
      startBrush(id, j, ds, out, split, n);
    };
    if (!RECIPE.colmap) return train(capDir(id));
    // COLMAP bundle adjustment of the ARKit poses first; fall back to ARKit poses if it does not register well
    j.state = 'aligning';
    const ba = capDir(id) + '-ba';
    const c = spawn('/usr/bin/python3', ['-I', COLMAP_REFINE, capDir(id), ba], {
      stdio: ['ignore', 'pipe', 'pipe'], env: { ...process.env, PATH: `/opt/homebrew/bin:${process.env.PATH || '/usr/bin:/bin'}` } });   // launchd PATH lacks Homebrew (colmap)
    let outText = '';
    c.stdout.on('data', d => { outText += d; }); c.stderr.on('data', d => { outText += d; });
    c.on('exit', code => {
      let rep = null;
      try { rep = JSON.parse(fs.readFileSync(path.join(ba, 'colmap-refine.json'), 'utf8')); } catch {}
      const good = code === 0 && rep && rep.registered >= 0.9 * rep.images;
      j.colmap = rep ? { registered: rep.registered, images: rep.images, refined: rep.refined, keptArkit: rep.keptArkit, movedCmMedian: rep.moved_cm.median, turnedDegMedian: rep.turned_deg.median,
        reprojPx: rep.analyzer && rep.analyzer['Mean reprojection error'], seconds: rep.seconds && rep.seconds.total, used: good } : { used: false, error: outText.slice(-300) };
      log(id, 'colmap', j.colmap);
      train(good ? ba : capDir(id));
    });
    return;
  } catch (e) { j.state = 'error'; j.error = String(e.message || e); busy = false; log(id, 'error', j.error); runNext(); }
}

function startBrush(id, j, ds, out, split, n) {
  try {
    const args = [ds, '--total-train-iters', RECIPE.steps, '--max-resolution', RECIPE.res, '--max-splats', RECIPE.maxSplats,
      '--sh-degree', RECIPE.shDegree, '--export-every', RECIPE.steps, '--export-path', out,
      ...(split.control ? ['--eval-every', RECIPE.steps, '--eval-save-to-disk'] : ['--eval-every', 1000000])].map(String);
    const p = spawn(BRUSH, args, { stdio: ['ignore', fs.openSync(path.join(out, 'log.txt'), 'w'), fs.openSync(path.join(out, 'log.txt'), 'a')] });
    p.on('exit', code => {
      try {
        if (j.rerun) {   // a refine arrived meanwhile: this result is stale, train again on the new split
          j.rerun = false; promoteSplit(id); j.state = 'queued'; queue.push(id); log(id, 're-queued for refine');
          busy = false; return runNext();
        }
        const ply = path.join(out, `export_${RECIPE.steps}.ply`);
        if (code !== 0 || !fs.existsSync(ply)) throw new Error(`brush exit ${code}`);
        j.state = 'packing';
        const meta = packPly(ply, path.join(out, 'model.bsz'));
        meta.recipe = RECIPE; meta.trainSeconds = Math.round((Date.now() - j.started) / 1000); meta.frames = n;
        meta.quality = score(id, out, split.control, ds);
        meta.poses = j.colmap || { used: false, reason: 'COLMAP off' };
        fs.writeFileSync(path.join(out, 'model.bsz.json'), JSON.stringify(meta));
        j.state = 'ready';
        log(id, 'ready', meta);
      } catch (e) { j.state = 'error'; j.error = String(e.message || e); log(id, 'error', j.error); }
      busy = false; runNext();
    });
  } catch (e) { j.state = 'error'; j.error = String(e.message || e); busy = false; log(id, 'error', j.error); runNext(); }
}

function receive(req, res, id, rel) {
  const want = String(req.headers['x-sha256'] || '').toLowerCase();
  if (!/^[0-9a-f]{64}$/.test(want)) return json(res, 400, { error: 'x-sha256 required' });
  const dir = capDir(id);
  const finalRel = rel.replace(/\.f16z$/, '.f16').replace(/\.plyz$/, '.ply');
  const final = path.join(dir, finalRel);
  fs.mkdirSync(path.dirname(final), { recursive: true });
  const tmp = `${final}.part-${process.pid}-${Date.now()}`;
  const hash = crypto.createHash('sha256');
  const chunks = []; let size = 0;
  req.on('data', c => { size += c.length; if (size > 40 * 1024 * 1024) { req.destroy(); return; } hash.update(c); chunks.push(c); });
  req.on('end', () => {
    const got = hash.digest('hex');
    if (got !== want) return json(res, 422, { error: 'sha256 mismatch', got });
    let body = Buffer.concat(chunks);
    try { if (rel !== finalRel) body = zlib.inflateRawSync(body); } catch { return json(res, 422, { error: 'bad deflate' }); }
    fs.writeFileSync(tmp, body);
    // a new phone split arrived (e.g. a refine appended frames): it becomes current at the next POST done
    if (finalRel === 'transforms.json' || finalRel === 'transforms_val.json') setSplitPending(id, true);
    fs.renameSync(tmp, final);
    json(res, 200, { ok: true, sha256: got, bytes: size });
  });
  req.on('error', () => { try { fs.unlinkSync(tmp); } catch {} });
}

function sendModel(req, res, id) {
  const f = path.join(outDir(id), 'model.bsz');
  if (!fs.existsSync(f)) return json(res, 404, { error: 'not ready' });
  const size = fs.statSync(f).size;
  const m = /^bytes=(\d+)-(\d*)$/.exec(req.headers.range || '');
  if (m) {   // resume an interrupted download
    const start = Number(m[1]), end = m[2] ? Number(m[2]) : size - 1;
    if (start >= size) { res.writeHead(416, { 'content-range': `bytes */${size}` }); return res.end(); }
    res.writeHead(206, { 'content-type': 'application/octet-stream', 'content-length': end - start + 1, 'content-range': `bytes ${start}-${end}/${size}`, 'accept-ranges': 'bytes' });
    return fs.createReadStream(f, { start, end }).pipe(res);
  }
  res.writeHead(200, { 'content-type': 'application/octet-stream', 'content-length': size, 'accept-ranges': 'bytes' });
  fs.createReadStream(f).pipe(res);
}

const server = http.createServer((req, res) => {
  const auth = req.headers.authorization || '';
  const ok = auth.length === TOKEN.length + 7 && crypto.timingSafeEqual(Buffer.from(auth), Buffer.from(`Bearer ${TOKEN}`));
  if (!ok) { req.resume(); return json(res, 401, { error: 'unauthorized' }); }
  const u = new URL(req.url, 'http://x');
  if (u.pathname === '/v1/ping') return json(res, 200, { ok: true, queue: queue.length, busy });
  const m = /^\/v1\/cap\/([^/]+)\/(.+)$/.exec(u.pathname);
  if (!m || !ID_RE.test(m[1])) { req.resume(); return json(res, 404, { error: 'not found' }); }
  const [, id, rest] = m;
  if (req.method === 'PUT' && FILE_RE.test(rest)) return receive(req, res, id, rest);
  if (req.method === 'HEAD' && FILE_RE.test(rest)) {
    const f = path.join(capDir(id), rest.replace(/\.f16z$/, '.f16').replace(/\.plyz$/, '.ply'));
    res.writeHead(fs.existsSync(f) ? 200 : 404); return res.end();
  }
  if (req.method === 'POST' && rest === 'done') {
    req.resume();
    const cur = jobs.get(id);
    if (!fs.existsSync(path.join(capDir(id), 'transforms.json'))) return json(res, 409, { error: 'transforms.json not uploaded' });
    if (!cur || cur.state === 'error' || cur.state === 'ready') {
      promoteSplit(id);
      jobs.set(id, { state: 'queued' }); queue.push(id); log(id, 'queued'); runNext();
    } else if (cur.state === 'queued') {
      promoteSplit(id);   // not started yet: it will prepare from the new split
    } else {
      cur.rerun = true; log(id, 'rerun requested while', cur.state);   // training/packing: run again after
    }
    return json(res, 200, status(id));
  }
  if (req.method === 'GET' && rest === 'status') { req.resume(); return json(res, 200, status(id)); }
  if (req.method === 'GET' && rest === 'model.bsz') { req.resume(); return sendModel(req, res, id); }
  req.resume(); json(res, 404, { error: 'not found' });
});
server.requestTimeout = 0;
server.keepAliveTimeout = 65000;
server.listen(PORT, HOST, () => log(`Blue Splat worker on http://${HOST}:${PORT} (brush ${fs.existsSync(BRUSH) ? 'ok' : 'MISSING'})`));
