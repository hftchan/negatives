#!/usr/bin/env node
// node serve.mjs config.json : serves your plug-in, camera profiles, film looks, and cross-device roll/edit sync.
// Private listener binds to cfg.host:cfg.port (Tailnet/localhost).
// Optional public listener (cfg.publicPort on 127.0.0.1, for Tailscale Funnel) requires a secret /<token>/ path prefix.
import { analysis, ENGINES } from './analyze.mjs';
import http from 'node:http';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import zlib from 'node:zlib';
import { randomUUID, randomBytes, createHash, timingSafeEqual } from 'node:crypto';
import { pack } from './pack.mjs';
import { positivePreview, autoThumb, userThumb } from './preview.mjs';
import { orientation, ownLook } from './orient.mjs';
import { fastRoute } from './fast.mjs';

const cfgPath = process.argv[2] || 'config.json';
const cfg = JSON.parse(fs.readFileSync(cfgPath, 'utf8'));
const web = new URL('./web/', import.meta.url).pathname;
const TY = {
  html: 'text/html; charset=utf-8',
  js: 'text/javascript',
  mjs: 'text/javascript',
  wasm: 'application/wasm',
  lua: 'text/plain',
  json: 'application/json',
  png: 'image/png',
};

if (!cfg.host || cfg.host === '0.0.0.0') {
  throw Error('Set "host" to a private address (127.0.0.1 or this machine\'s Tailscale address)');
}

const mid = cfg.state + '.machine';
if (!fs.existsSync(mid)) fs.writeFileSync(mid, randomUUID());
const machine = fs.readFileSync(mid, 'utf8').trim();

const stateDir = path.dirname(cfg.state);
const syncDir = cfg.sync || path.join(stateDir, 'sync');
const rollsDir = path.join(syncDir, 'rolls');
fs.mkdirSync(rollsDir, { recursive: true });

// Photos stop coming in while this much is still free: a full disk takes the whole computer down, not only the sync
const keepFree = (cfg.keepFreeGB ?? 5) * 1e9;
function roomFor(bytes) {
  const { bavail, bsize } = fs.statfsSync(rollsDir);
  return bavail * bsize - bytes >= keepFree;
}
/** Reads a photo nobody keeps to its end: the app only looks at the answer after sending everything */
const drain = q => new Promise(ok => {
  if (q.readableEnded || q.destroyed) return ok();
  q.on('end', ok).on('error', ok).on('close', ok).resume();
});
// Halves of photos from when this program or the computer stopped during an upload
for (const id of fs.readdirSync(rollsDir)) {
  const raw = path.join(rollsDir, id, 'raw');
  if (!fs.existsSync(raw)) continue;
  for (const f of fs.readdirSync(raw)) {
    if (!/^\.[0-9a-f-]{36}\.tmp$/.test(f)) continue;
    const p = path.join(raw, f);
    if (Date.now() - fs.statSync(p).mtimeMs > 3600e3) fs.rmSync(p, { force: true });
  }
}

// ---- Live link to the devices (server-sent events) ----
const sseClients = new Set();
function broadcastSync(evt) {
  const line = `event: sync\ndata: ${JSON.stringify(evt)}\n\n`;
  for (const res of sseClients) {
    // a device that stopped listening without saying so: let it connect again instead of piling up
    if (res.writableLength > 1e6) { sseClients.delete(res); res.destroy(); continue; }
    try { res.write(line); } catch { sseClients.delete(res); }
  }
}
setInterval(() => {
  for (const res of sseClients) {
    try { res.write(': ping\n\n'); } catch { sseClients.delete(res); }
  }
}, 20000).unref();


const tokenFile = cfg.tokenFile || path.join(stateDir, 'token');
let publicToken = '';
if (cfg.publicPort) {
  if (!fs.existsSync(tokenFile)) {
    fs.writeFileSync(tokenFile, randomBytes(24).toString('base64url'), { mode: 0o600 });
  }
  publicToken = fs.readFileSync(tokenFile, 'utf8').trim();
  if (publicToken.length < 20) throw Error('Public token in ' + tokenFile + ' is too short');
}
/** The address that never changes. A device that got in with a temporary one keeps this one instead (it already holds the key). */
function permanent() {
  try {
    const l = fs.readFileSync(cfg.connection || path.join(stateDir, 'Negatives-connection.txt'), 'utf8').split(/\s+/).find(w => /^https:\/\/[^/]+\/./.test(w))?.replace(/\/+$/, '');
    return l && l.endsWith('/' + publicToken) && !/\.trycloudflare\.com\//.test(l) ? l : '';
  } catch { return ''; }
}
// Originals may take a quicker road than the permanent address (see fast.mjs)
const fast = cfg.publicPort && cfg.fast ? fastRoute(cfg.fast, publicToken) : null;

const body = (q, max) => new Promise((ok, no) => {
  const b = [];
  let n = 0;
  q.on('data', d => {
    n += d.length;
    if (n > max) { no(Error('too big')); q.destroy(); return; }
    b.push(d);
  });
  q.on('end', () => ok(Buffer.concat(b)));
  q.on('error', no);
});

const tree = (d, r = '') => !d || !fs.existsSync(d)
  ? []
  : fs.readdirSync(d, { withFileTypes: true }).flatMap(e => e.isDirectory() ? tree(path.join(d, e.name), r + e.name + '/') : [r + e.name]);

// what the plug-in saves for itself (presets, roll list, licence backup) lives next to its settings
const own = cfg.state + '.files';
const PS = 'Library/Application Support/Negative Lab Pro/Presets/';

function bundle() {
  const l = [], b = [];
  const put = (n, f) => { const x = fs.readFileSync(f); l.push([n, x.length]); b.push(x); };
  for (const f of tree(cfg.presets)) put('/state/' + PS + f, path.join(cfg.presets, f));
  for (const f of tree(own)) put('/state/' + f, path.join(own, f));
  for (const d of ['', 'profiles', 'img']) {
    for (const f of fs.readdirSync(path.join(cfg.plugin, d))) {
      const p = path.join(cfg.plugin, d, f);
      if (!fs.statSync(p).isFile()) continue;
      const x = fs.readFileSync(p);
      l.push([path.posix.join('/plugin', d, f), x.length]);
      b.push(x);
    }
  }
  const h = Buffer.from(JSON.stringify(l)), n = Buffer.alloc(4);
  n.writeUInt32LE(h.length);
  return Buffer.concat([n, h, ...b]);
}

const un = s => s.replace(/&quot;/g, '"').replace(/&apos;/g, "'").replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&amp;/g, '&');
const attrs = x => Object.fromEntries([...x.matchAll(/crs:(\w+)="([^"]*)"/g)].map(m => [m[1], un(m[2])]));
const alt = (x, k) => un(new RegExp(`<crs:${k}>[\\s\\S]*?x-default">([^<]*)<`).exec(x)?.[1] || '');
const META = /^(PresetType|Cluster|UUID|Supports\w+|Requires\w+|CameraModelRestriction|Copyright|ContactInfo|Version|HasSettings|CameraProfileDigest|Table_\w+)$/;
const val = v => /^(true|false)$/i.test(v) ? /^t/i.test(v) : v !== '' && isFinite(v) ? +v : v;

let nl = 0;
const keys = [], looks = new Map(), presets = [];
for (const f of tree(cfg.looks)) {
  if (!/\.xmp$/i.test(f)) continue;
  const p = path.join(cfg.looks, f), x = fs.readFileSync(p, 'utf8');
  const k = /<crs:Look>([\s\S]*)<\/crs:Look>/.exec(x), top = k ? x.replace(k[0], '') : x, a = attrs(top);
  if (a.PresetType === 'Look') {
    for (const key of [a.UUID, a.RGBTable, alt(top, 'Name')]) if (key) looks.set(key, p);
    nl++;
    if (a.RGBTable) keys.push(a.RGBTable);
    continue;
  }
  const s = Object.fromEntries(Object.entries(a).filter(([key]) => !META.test(key)).map(([key, v]) => [key, val(v)]));
  if (k) {
    const l = attrs(k[1]);
    s.Look = {
      Name: l.Name || '',
      ...(l.Name ? {
        Amount: +(l.Amount ?? 1),
        UUID: l.UUID,
        Group: alt(k[1], 'Group'),
        SupportsMonochrome: val(l.SupportsMonochrome || 'false'),
        SupportsOutputReferred: val(l.SupportsOutputReferred || 'false'),
      } : {}),
    };
  }
  presets.push({ name: alt(top, 'Name'), uuid: a.UUID, group: alt(top, 'Group'), settings: s });
}
const PJ = JSON.stringify(presets), LK = JSON.stringify(keys);
console.log(presets.length, 'presets,', nl, 'film looks');

const PUB = /^(?!.*\.(local|internal|lan|home|arpa|ts\.net)$)([a-z0-9-]+\.)+[a-z]{2,}$/;
const norm = s => s.toLowerCase().replace(/[^a-z0-9+]/g, '');

let dcpPackBuf = null;
function buildDcpPack() {
  if (dcpPackBuf) return dcpPackBuf;
  const files = cfg.dcp && fs.existsSync(cfg.dcp) ? fs.readdirSync(cfg.dcp).filter(f => /\.dcp$/i.test(f)).sort() : [];
  const SZ = [0, 1, 1, 2, 4, 8, 1, 1, 2, 4, 8, 4, 8], blobMap = new Map(), blobs = [], cams = {};
  for (const f of files) {
    const d = fs.readFileSync(path.join(cfg.dcp, f));
    if (d.length < 12) continue;
    const n = d.readUInt16LE(8);
    if (d.length < 10 + 12 * n) continue;
    const tags = [];
    for (let i = 0; i < n; i++) {
      const o = 10 + 12 * i, t = d.readUInt16LE(o), y = d.readUInt16LE(o + 2), c = d.readUInt32LE(o + 4);
      if (y >= 13) continue;
      const z = SZ[y] * c, p = z > 4 ? d.readUInt32LE(o + 8) : o + 8;
      if (p + z > d.length) continue;
      const b = d.subarray(p, p + z);
      if (z > 128) {
        const h = createHash('sha256').update(b).digest('hex');
        let idx = blobMap.get(h);
        if (idx === undefined) { idx = blobs.length; blobMap.set(h, idx); blobs.push(Buffer.from(b)); }
        tags.push([t, y, c, idx]);
      } else {
        tags.push([t, y, c, b.toString('base64')]);
      }
    }
    const m = /^Negative Lab - (.+) v2\.3\.dcp$/i.exec(f);
    cams[norm(m ? m[1] : f)] = tags;
  }
  const meta = Buffer.from(JSON.stringify({ blobs: blobs.map(b => b.length), cams })), hdr = Buffer.alloc(4);
  hdr.writeUInt32LE(meta.length);
  dcpPackBuf = zlib.deflateSync(Buffer.concat([hdr, meta, ...blobs]), { level: 6 });
  console.log(`dcp-pack: ${Object.keys(cams).length} cameras, ${blobs.length} shared blobs, ${(dcpPackBuf.length / 1024).toFixed(0)} KB compressed`);
  return dcpPackBuf;
}

// ---- Cross-device Roll & Edit Sync ----
const ROLL_RE = /^[A-Za-z0-9_-][A-Za-z0-9._-]{0,79}$/;
const validName = n => typeof n === 'string' && n.length > 0 && n.length <= 180 && !n.startsWith('.') && !/[\/\\\0]/.test(n) && n !== '..';

const readJSON = f => { try { return JSON.parse(fs.readFileSync(f, 'utf8')); } catch { return null; } };

function rollPaths(id) {
  const dir = path.join(rollsDir, id);
  return { dir, meta: path.join(dir, 'meta.json'), rawDir: path.join(dir, 'raw'), thumbsDir: path.join(dir, 'thumbs') };
}

function readRollMeta(id) {
  const { meta, rawDir } = rollPaths(id);
  if (!fs.existsSync(meta)) return null;
  const obj = JSON.parse(fs.readFileSync(meta, 'utf8'));
  obj.photos = obj.photos && typeof obj.photos === 'object' ? obj.photos : {};
  // What is on the disk decides, not what was written down earlier
  for (const p of Object.values(obj.photos)) p.hasRaw = false;
  if (fs.existsSync(rawDir)) {
    for (const f of fs.readdirSync(rawDir)) {
      if (f.startsWith('.')) continue;
      const p = path.join(rawDir, f);
      let st;
      try { st = fs.statSync(p); } catch { continue; }
      if (!st.isFile()) continue;
      if (!Object.hasOwn(obj.photos, f)) obj.photos[f] = { rot: 0, angle: 0, stretch: 0, updatedAt: Math.floor(st.mtimeMs) };
      obj.photos[f].size = st.size;
      obj.photos[f].hasRaw = true;
    }
  }
  return obj;
}

function writeRollMeta(id, obj) {
  const { dir, meta } = rollPaths(id);
  fs.mkdirSync(dir, { recursive: true });
  const tmp = meta + '.tmp~';
  fs.writeFileSync(tmp, JSON.stringify(obj));
  fs.renameSync(tmp, meta);
}

/** Read each original's size once per edit. The merge and write are
 * synchronous, so this request can return the snapshot it just updated. */
function mergeRoll(id, incoming) {
  const before = readRollMeta(id);
  const cur = before || { id, name: incoming.name || id, updatedAt: 0, nameUpdatedAt: 0, photos: {} };
  const { name, nameUpdatedAt, deletedAt, updatedAt, filmsUpdatedAt } = cur;
  const changed = [];
  const inNameTs = Number(incoming.nameUpdatedAt ?? incoming.updatedAt ?? 0);
  const curNameTs = Number(cur.nameUpdatedAt ?? cur.updatedAt ?? 0);
  if (typeof incoming.name === 'string' && incoming.name.trim() && inNameTs > curNameTs) {
    cur.name = incoming.name.trim().slice(0, 80);
    cur.nameUpdatedAt = inNameTs;
  }
  // where you say a film starts and what it is called: { photo name: film name, '' for a start without a name, '-' for no start here }
  if (incoming.films && typeof incoming.films === 'object' && Number(incoming.filmsUpdatedAt) > Number(cur.filmsUpdatedAt || 0)) {
    cur.films = Object.fromEntries(Object.entries(incoming.films).filter(([n, t]) => validName(n) && typeof t === 'string').slice(0, 1000).map(([n, t]) => [n, t.trim().slice(0, 60)]));
    cur.filmsUpdatedAt = Number(incoming.filmsUpdatedAt);
  }
  if (incoming.deletedAt && Number(incoming.deletedAt) >= Number(cur.updatedAt || 0)) {
    cur.deletedAt = Number(incoming.deletedAt);
  } else if (cur.deletedAt && Number(incoming.updatedAt || 0) > Number(cur.deletedAt)) {
    delete cur.deletedAt;
  }
  const inPhotos = incoming.photos && typeof incoming.photos === 'object' ? incoming.photos : {};
  let maxTs = Number(cur.updatedAt || 0);
  for (const [fname, p] of Object.entries(inPhotos)) {
    if (!validName(fname) || !p || typeof p !== 'object') continue;
    const prev = Object.hasOwn(cur.photos, fname) ? cur.photos[fname] : undefined;
    const inTs = Number(p.updatedAt ?? incoming.updatedAt ?? 0);
    const prevTs = Number(prev?.updatedAt || 0);
    if (!prev || inTs > prevTs) {
      changed.push(fname);
      cur.photos[fname] = {
        ...prev,
        rot: Number.isFinite(p.rot) ? (p.rot & 3) : (prev?.rot ?? 0),
        // turned by hand? Apps from before 3.7 do not say: then a new rotation means yes
        turned: typeof p.turned === 'boolean' ? p.turned : prev?.turned || (Number.isFinite(p.rot) && (p.rot & 3) !== (prev?.rot ?? 0)) || undefined,
        snap: p.snap !== undefined ? p.snap : (prev?.snap ?? null),
        angle: Number.isFinite(p.angle) ? p.angle : (prev?.angle ?? 0),
        stretch: Number.isFinite(p.stretch) ? p.stretch : (prev?.stretch ?? 0),
        versions: p.versions !== undefined ? p.versions : prev?.versions,
        filmLab: p.filmLab !== undefined ? p.filmLab : prev?.filmLab,
        deletedAt: Number(p.deletedAt) > 0 ? Number(p.deletedAt) : undefined,
        updatedAt: Math.max(inTs, prevTs),
        size: prev?.size ?? p.size,
        hasRaw: prev?.hasRaw ?? false,
      };
    }
    if (inTs > maxTs) maxTs = inTs;
  }
  cur.updatedAt = Math.max(maxTs, cur.nameUpdatedAt || 0, cur.filmsUpdatedAt || 0, Number(incoming.updatedAt || 0), cur.deletedAt || 0);
  const whole = !before || name !== cur.name || deletedAt !== cur.deletedAt || filmsUpdatedAt !== cur.filmsUpdatedAt;
  if (whole || changed.length || updatedAt !== cur.updatedAt || nameUpdatedAt !== cur.nameUpdatedAt) {
    writeRollMeta(id, cur);
  }
  // A first POST can adopt originals which predate the metadata file.
  return { merged: before ? cur : readRollMeta(id), changed, whole };
}

/** only these photos of a roll. Says so, so nobody takes the others for gone */
function part(m, names) {
  return { ...m, partial: true, photos: Object.fromEntries(names.filter(n => Object.hasOwn(m.photos, n)).map(n => [n, m.photos[n]])) };
}

function listAllRolls() {
  if (!fs.existsSync(rollsDir)) return [];
  const out = [];
  for (const id of fs.readdirSync(rollsDir).sort()) {
    if (!ROLL_RE.test(id)) continue;
    try {
      const m = readRollMeta(id);
      if (m) out.push(m);
    } catch (e) {
      console.log('sync roll read error', id, e.message);
    }
  }
  out.sort((a, b) => (b.updatedAt || 0) - (a.updatedAt || 0));
  return out;
}

const rolls = analysis({ cfg, rollPaths, broadcast: broadcastSync });
const upright = orientation({ cfg, stateDir, rollsDir, rollPaths, broadcast: broadcastSync });
upright.check();

// The small picture a Fujifilm raw file carries inside its preview (about 9 KB): shows a roll before its originals are fetched
const previews = new Map();
async function preview(file) {
  const h = await fs.promises.open(file);
  try {
    const st = await h.stat(), key = st.size + ':' + st.mtimeMs, old = previews.get(file);
    if (old?.key === key) return old.data;
    let data = null;
    const head = Buffer.alloc(92);
    if ((await h.read(head, 0, 92, 0)).bytesRead === 92 && head.toString('latin1', 0, 15) === 'FUJIFILMCCD-RAW') {
      const b = Buffer.alloc(Math.min(65536 + 32, head.readUInt32BE(88)));
      const { bytesRead } = await h.read(b, 0, b.length, head.readUInt32BE(84));
      try { data = exifThumb(b.subarray(0, bytesRead)); } catch { /* damaged: shown without a picture */ }
    }
    previews.set(file, { key, data });
    return data;
  } finally { await h.close(); }
}
function exifThumb(b) {
  if (b.readUInt16BE(0) !== 0xffd8 || b.toString('latin1', 6, 10) !== 'Exif') return null;
  const e = b.subarray(12), le = e.toString('latin1', 0, 2) === 'II';
  const u16 = o => le ? e.readUInt16LE(o) : e.readUInt16BE(o), u32 = o => le ? e.readUInt32LE(o) : e.readUInt32BE(o);
  const first = u32(4), second = u32(first + 2 + 12 * u16(first));
  if (!second) return null;
  let at = 0, n = 0;
  for (let i = 0; i < u16(second); i++) {
    const o = second + 2 + 12 * i;
    if (u16(o) === 0x201) at = u32(o + 8);
    if (u16(o) === 0x202) n = u32(o + 8);
  }
  const t = e.subarray(at, at + n);
  return at && n > 100 && t.length === n && t.readUInt16BE(0) === 0xffd8 ? Buffer.from(t) : null;
}

function checkToken(rawUrl) {
  const m = /^\/([^/?#]+)(\/.*)?$/.exec(rawUrl);
  if (!m) return null;
  const got = Buffer.from(m[1]);
  const exp = Buffer.from(publicToken);
  if (got.length !== exp.length || !timingSafeEqual(got, exp)) return null;
  return m[2] || '/';
}

async function handle(q, s, isPublic) {
  const send = (c, b, t = 'text/plain') => {
    s.writeHead(c, { 'content-type': t, 'content-length': Buffer.byteLength(b), 'cache-control': 'no-cache' });
    s.end(b);
  };
  try {
    let rawUrl = q.url || '/';
    if (isPublic && fast?.mine(rawUrl)) {
      const f = fast.open(rawUrl);
      if (!f || (q.method !== 'GET' && q.method !== 'HEAD')) return send(404, 'not found');
      if (f.ping) return send(200, 'ok');
      const file = ROLL_RE.test(f.roll) && validName(f.name) ? path.join(rollPaths(f.roll).rawDir, f.name) : '';
      if (!file || !fs.existsSync(file)) return send(404, 'no raw');
      if (q.method === 'GET') fast.follow(f, s);
      return streamFile(q, s, file, 'application/octet-stream', undefined, 'private, no-store');
    }
    if (isPublic) {
      const stripped = checkToken(rawUrl);
      if (stripped === null) return send(404, 'not found');
      rawUrl = stripped;
    }
    const u = URL.parse(rawUrl.replace(/^\/+/, '/'), 'http://x');
    if (!u) return send(400, 'bad address');
    if (q.method === 'POST' && q.headers.origin && new URL(q.headers.origin).host !== q.headers.host) {
      return send(403, 'other site');
    }

    // ---- Sync API ----
    if (u.pathname === '/sync/preferences' && q.method === 'POST') {
      let updates;
      try { updates = JSON.parse(await body(q, 2e6)); } catch { return send(400, 'bad preferences'); }
      if (!updates || Array.isArray(updates) || typeof updates !== 'object') return send(400, 'bad preferences');
      const file = path.join(syncDir, 'preferences.json');
      const current = fs.existsSync(file) ? JSON.parse(fs.readFileSync(file, 'utf8')) : {};
      let changed = false;
      for (const [key, entry] of Object.entries(updates)) {
        if (!/^(editor\.(grid|strip|largeThumbs)|export|preset\.[a-f0-9-]{36})$/i.test(key) ||
            !Number.isSafeInteger(entry?.updatedAt) || entry.updatedAt < 1 ||
            (entry.value != null && typeof entry.value !== 'string')) return send(400, 'invalid setting');
        if (entry.updatedAt > (current[key]?.updatedAt ?? 0)) {
          current[key] = { updatedAt: entry.updatedAt, value: entry.value ?? null };
          changed = true;
        }
      }
      const data = JSON.stringify(current);
      if (Buffer.byteLength(data) > 2e6) return send(413, 'preferences too large');
      if (changed) {
        fs.writeFileSync(file + '.tmp', data, { mode: 0o600 });
        fs.renameSync(file + '.tmp', file);
        broadcastSync({ type: 'preferences', updatedAt: Date.now(), sender: q.headers['x-client-id'] || '' });
      }
      return send(200, data, TY.json);
    }
    if (u.pathname === '/sync/events' && q.method === 'GET') {
      if (sseClients.size >= 32) return send(503, 'too many listeners');
      s.writeHead(200, {
        'content-type': 'text/event-stream; charset=utf-8',
        'cache-control': 'no-cache, no-transform',
        'connection': 'keep-alive',
        'x-accel-buffering': 'no',
      });
      s.write(`event: ready\ndata: ${JSON.stringify({ ok: true, time: Date.now() })}\n\n`);
      sseClients.add(s);
      q.on('close', () => sseClients.delete(s));
      return;
    }
    if (u.pathname === '/sync/sensorcal') {
      const id = u.searchParams.get('id') || '';
      if (!ROLL_RE.test(id)) return send(400, 'bad roll id');
      const c = rolls.calibration(id);
      return c ? send(200, c.text, 'text/plain; charset=utf-8') : send(404, 'not measured yet');
    }
    if (u.pathname === '/sync/report') {
      const id = u.searchParams.get('id') || '';
      if (!ROLL_RE.test(id)) return send(400, 'bad roll id');
      const { code, body } = rolls.look(id);
      return send(code, JSON.stringify(body), TY.json);
    }
    if (u.pathname === '/sync/analyze') {
      const id = u.searchParams.get('id') || '';
      if (!ROLL_RE.test(id)) return send(400, 'bad roll id');
      if (q.method === 'POST') {
        const engine = u.searchParams.get('engine') || 'native';
        if (!/^(native|neon|astra|opus)$/.test(engine)) return send(400, 'bad engine');
        const { code, ...r } = rolls.start(id, engine);
        return send(code, JSON.stringify(r), TY.json);
      }
      const j = rolls.status(id);
      return j ? send(200, JSON.stringify(j), TY.json) : send(404, 'no analysis yet');
    }
    if (u.pathname === '/sync/ping') return send(200, JSON.stringify({ ok: true, sync: true, sse: true, sensorcal: true, orient: upright.on, previews: 3, engines: ENGINES, report: true, ...(isPublic && permanent() && { home: permanent() }), rolls: listAllRolls().length }), TY.json);
    if (u.pathname === '/sync/rolls') return send(200, JSON.stringify({ rolls: listAllRolls().map(upright.add) }), TY.json);
    if (u.pathname === '/sync/roll') {
      const id = u.searchParams.get('id') || '';
      if (!ROLL_RE.test(id)) return send(400, 'bad roll id');
      if (q.method === 'POST') {
        const incoming = JSON.parse((await body(q, 16e6)).toString('utf8'));
        const { merged, changed, whole } = mergeRoll(id, incoming);
        // a retry or an echo is not news for the other devices
        if (whole || changed.length) broadcastSync({ type: 'roll', id, updatedAt: merged.updatedAt || Date.now(), sender: q.headers['x-client-id'] || '', ...(!whole && changed.length <= 40 && { photos: changed }) });
        return send(200, JSON.stringify(upright.add(u.searchParams.get('part') === '1' ? part(merged, Object.keys(incoming.photos || {})) : merged)), TY.json);
      }
      let m = readRollMeta(id);
      if (m && u.searchParams.has('photo')) m = part(m, u.searchParams.getAll('photo'));
      return m ? send(200, JSON.stringify(upright.add(m)), TY.json) : send(404, 'no roll');
    }
    if (u.pathname === '/sync/previews') {
      const id = u.searchParams.get('roll') || '';
      if (!ROLL_RE.test(id)) return send(400, 'bad roll id');
      const invert = u.searchParams.get('invert') === '1';
      const { rawDir, thumbsDir } = rollPaths(id), out = {};
      const names = fs.existsSync(rawDir) ? fs.readdirSync(rawDir).filter(validName) : [];
      const edits = readRollMeta(id)?.photos || {}, own = n => ownLook(edits[n]) && fs.existsSync(userThumb(thumbsDir, n));
      if (q.method === 'POST') {
        // the device says which pictures it has; it gets the others, some at a time. rot: how your own edit was turned when it was drawn
        const { have = {} } = JSON.parse((await body(q, 4e6)).toString('utf8') || '{}'), rots = readJSON(path.join(thumbsDir, 'own.json')) || {}, tags = {}, need = [];
        for (const n of names.sort()) {
          const mine = own(n), st = fs.statSync(mine ? userThumb(thumbsDir, n) : autoThumb(thumbsDir, n), { throwIfNoEntry: false });
          tags[n] = (mine ? 'u' : 'a') + Math.floor(st?.mtimeMs || 0);
          if (have[n] !== tags[n]) need.push(n);
        }
        const now = need.slice(0, 48);
        const worker = async () => {
          for (let n; (n = now.shift());) {
            const mine = tags[n][0] === 'u', b = mine ? await fs.promises.readFile(userThumb(thumbsDir, n)).catch(() => null) : await positivePreview(path.join(rawDir, n), thumbsDir, n, upright.positive).catch(() => null);
            const st = fs.statSync(mine ? userThumb(thumbsDir, n) : autoThumb(thumbsDir, n), { throwIfNoEntry: false }), t = b || await preview(path.join(rawDir, n)).catch(() => null);
            out[n] = { jpg: t ? t.toString('base64') : null, tag: tags[n][0] + Math.floor(st?.mtimeMs || 0), ...(mine && { rot: rots[n] ?? edits[n]?.rot ?? 0 }) };
          }
        };
        await Promise.all([worker(), worker(), worker()]);
        return send(200, JSON.stringify({ photos: out, more: need.length > 48 }), TY.json);
      }
      if (invert) {
        let idx = 0;
        const worker = async () => {
          while (idx < names.length) {
            const n = names[idx++];
            const file = path.join(rawDir, n);
            const t = (own(n) && await fs.promises.readFile(userThumb(thumbsDir, n)).catch(() => null)) || (await positivePreview(file, thumbsDir, n, upright.positive).catch(() => null))
              || (await preview(file).catch(() => null));
            if (t) out[n] = t.toString('base64');
          }
        };
        await Promise.all(Array.from({ length: Math.min(4, names.length) }, worker));
      } else {
        for (const n of names) {
          const t = await preview(path.join(rawDir, n)).catch(() => null);
          if (t) out[n] = t.toString('base64');
        }
      }
      return send(200, JSON.stringify(out), TY.json);
    }
    if (u.pathname === '/sync/thumb' && q.method === 'POST') {
      const id = u.searchParams.get('roll') || '';
      const name = u.searchParams.get('name') || '';
      if (!ROLL_RE.test(id) || !validName(name)) return send(400, 'bad thumb path');
      const b = await body(q, 512 * 1024);
      if (b.length < 100 || b[0] !== 0xff || b[1] !== 0xd8) return send(400, 'bad jpeg');
      const { thumbsDir } = rollPaths(id);
      fs.mkdirSync(thumbsDir, { recursive: true });
      const dest = userThumb(thumbsDir, name), list = path.join(thumbsDir, 'own.json');
      if (/^[0-3]$/.test(u.searchParams.get('rot') || '')) fs.writeFileSync(list, JSON.stringify({ ...readJSON(list), [name]: Number(u.searchParams.get('rot')) }), { mode: 0o600 });
      const tmp = dest + '.' + randomUUID() + '.tmp';
      fs.writeFileSync(tmp, b, { mode: 0o600 });
      fs.renameSync(tmp, dest);
      return send(200, JSON.stringify({ ok: true, size: b.length }), TY.json);
    }
    if (u.pathname === '/sync/delete' && q.method === 'POST') {
      const id = u.searchParams.get('id') || '';
      if (!ROLL_RE.test(id)) return send(400, 'bad roll id');
      const { dir, meta, rawDir } = rollPaths(id);
      // The self-test's own roll leaves nothing behind
      upright.forget(id);
      if (id === 'synctest') { fs.rmSync(dir, { recursive: true, force: true }); return send(200, JSON.stringify({ ok: true, deletedAt: Date.now() }), TY.json); }
      const cur = readRollMeta(id) || { id, name: id, photos: {} };
      const at = Date.now();
      // Originals are never erased here: they move to sync/trash with the edits they had
      if (fs.existsSync(rawDir)) {
        const bin = path.join(syncDir, 'trash', id + '-' + at);
        fs.mkdirSync(bin, { recursive: true });
        if (fs.existsSync(meta)) fs.copyFileSync(meta, path.join(bin, 'meta.json'));
        fs.renameSync(rawDir, path.join(bin, 'raw'));
      }
      cur.deletedAt = cur.updatedAt = at;
      for (const p of Object.values(cur.photos)) p.hasRaw = false;
      writeRollMeta(id, cur);
      return send(200, JSON.stringify({ ok: true, deletedAt: cur.deletedAt }), TY.json);
    }
    if (u.pathname === '/sync/raw') {
      const id = u.searchParams.get('roll') || '';
      const name = u.searchParams.get('name') || '';
      if (!ROLL_RE.test(id) || !validName(name)) return send(400, 'bad raw path');
      const { rawDir } = rollPaths(id);
      const dest = path.join(rawDir, name);
      if (q.method === 'POST') {
        const held = fs.existsSync(dest);
        if (held || !roomFor(Number(q.headers['content-length']) || 0)) {
          await drain(q);
          return held ? send(409, 'RAW already exists') : send(507, 'disk full');
        }
        fs.mkdirSync(rawDir, { recursive: true });
        const tmp = path.join(rawDir, '.' + randomUUID() + '.tmp');
        let bytes = 0, full = false;
        const MAX_RAW = 250 * 1024 * 1024;
        await new Promise((ok, no) => {
          const ws = fs.createWriteStream(tmp, { mode: 0o600 });
          q.on('data', chunk => {
            bytes += chunk.length;
            if (bytes > MAX_RAW) { q.destroy(); ws.destroy(); no(Error('raw too big')); }
          });
          q.on('error', e => { ws.destroy(); no(e); });
          ws.on('error', no);
          ws.on('finish', ok);
          q.pipe(ws);
        }).catch(err => {
          fs.rmSync(tmp, { force: true });
          if (err.code !== 'ENOSPC') throw err;
          full = true;
        });
        if (full) {
          await drain(q);
          return send(507, 'disk full');
        }
        // A stale upload must never replace an original that another client just saved.
        try {
          if (!bytes) return send(400, 'empty RAW');
          fs.linkSync(tmp, dest);
        } catch (e) {
          if (e.code === 'EEXIST') return send(409, 'RAW already exists');
          throw e;
        } finally {
          fs.rmSync(tmp, { force: true });
        }
        // Ensure meta.json exists and records size
        const m = readRollMeta(id) || { id, name: id, updatedAt: Date.now(), photos: {} };
        if (!m.photos[name]) m.photos[name] = { rot: 0, angle: 0, stretch: 0, updatedAt: Date.now() };
        m.photos[name].size = bytes;
        m.photos[name].hasRaw = true;
        writeRollMeta(id, m);
        const { thumbsDir } = rollPaths(id);
        if (upright.on) upright.check(id);
        else positivePreview(dest, thumbsDir, name).catch(() => {});
        return send(200, JSON.stringify({ ok: true, size: bytes }), TY.json);
      }
      if (!fs.existsSync(dest)) return send(404, 'no raw');
      const quicker = isPublic && q.method === 'GET' && !q.headers['cf-ray'] && fast?.offer(id, name, [q.headers['x-forwarded-for'], q.headers['user-agent']].join(' '), /^bytes=[1-9]\d*-$/.test(q.headers.range || ''));
      if (quicker) {
        s.writeHead(307, { location: quicker, 'content-length': 0, 'cache-control': 'no-store' });
        return s.end();
      }
      return streamFile(q, s, dest, 'application/octet-stream');
    }

    // ---- Existing Plug-in / Asset Endpoints ----
    if (u.pathname === '/bundle') return send(200, bundle(), 'application/octet-stream');
    if (u.pathname === '/dcp-pack') return send(200, buildDcpPack(), 'application/octet-stream');
    if (u.pathname === '/state') {
      if (q.method === 'POST') {
        const b = await body(q, 4e6), t = cfg.state + '.tmp';
        if (b[0] !== 123) return send(400, 'bad state');
        fs.writeFileSync(t, b);
        fs.renameSync(t, cfg.state);
        return send(200, 'ok');
      }
      return send(200, JSON.stringify({ machine, prefs: fs.existsSync(cfg.state) ? fs.readFileSync(cfg.state, 'utf8') : '{}' }), TY.json);
    }
    if (u.pathname === '/webpack') {
      const p = pack(web);
      return p.v === u.searchParams.get('have') ? send(204, '') : send(200, p.data, 'application/octet-stream');
    }
    if (u.pathname === '/presets') return send(200, PJ, TY.json);
    if (u.pathname === '/look') {
      const f = looks.get(u.searchParams.get('id'));
      return f ? send(200, fs.readFileSync(f), 'text/xml') : send(404, 'no look');
    }
    if (u.pathname === '/own' && q.method === 'POST') {
      const n = u.searchParams.get('path') || '', f = path.join(own, n);
      if (!/^(Library|home)\//.test(n) || n.includes('\0') || n.split('/').some(x => !x || x === '.' || x === '..') || tree(own).length > 2000) {
        return send(400, 'bad path');
      }
      if (u.searchParams.has('gone')) { fs.rmSync(f, { force: true }); return send(200, 'ok'); }
      const b = await body(q, 8e6);
      fs.mkdirSync(path.dirname(f), { recursive: true });
      fs.writeFileSync(f + '.tmp~', b);
      fs.renameSync(f + '.tmp~', f);
      return send(200, 'ok');
    }
    if (u.pathname === '/dcp') {
      const w = norm('Negative Lab - ' + u.searchParams.get('name') + ' v2.3.dcp');
      const f = fs.readdirSync(cfg.dcp).find(f => norm(f) === w);
      return f ? send(200, fs.readFileSync(path.join(cfg.dcp, f)), 'application/octet-stream') : send(404, 'no profile');
    }
    if (u.pathname === '/relay' && q.method === 'POST') {
      const r = JSON.parse((await body(q, 1e6)).toString('utf8')), h = new URL(r.url);
      if (h.protocol !== 'https:' || !(cfg.relay || []).includes(h.hostname)) {
        console.log('plug-in asked for', h.hostname, '- not in "relay"');
        return send(200, JSON.stringify({ error: 'not allowed: ' + h.hostname, ask: PUB.test(h.hostname) && h.protocol === 'https:' ? h.hostname : undefined }), TY.json);
      }
      const x = await fetch(h, {
        method: r.method.toUpperCase(),
        body: r.method === 'post' ? r.body || '' : undefined,
        headers: Object.fromEntries((r.headers || []).filter(x => x.field).map(x => [x.field, x.value])),
        redirect: 'error',
        signal: AbortSignal.timeout(20000),
      });
      return send(200, JSON.stringify({ status: x.status, body: await x.text() }), TY.json);
    }
    if (u.pathname === '/allow' && q.method === 'POST') {
      const h = u.searchParams.get('host') || '';
      if (!PUB.test(h)) return send(400, 'not a public host');
      if (!(cfg.relay ||= []).includes(h)) {
        cfg.relay.push(h);
        const c = JSON.parse(fs.readFileSync(cfgPath, 'utf8'));
        c.relay = cfg.relay;
        fs.writeFileSync(cfgPath, JSON.stringify(c, null, 1) + '\n');
      }
      console.log('allowed', h);
      return send(200, 'ok');
    }
    if (u.pathname === '/looks') return send(200, LK, TY.json);
    if (u.pathname === '/log' && q.method === 'POST') {
      console.log('phone:', (await body(q, 1e5)).toString().slice(0, 4000));
      return send(200, 'ok');
    }
    if (u.pathname === '/report' && q.method === 'POST') {
      const r = u.searchParams.get('run') || '', n = u.searchParams.get('name') || '';
      const d = path.join(stateDir, 'reports', r);
      if (!/^[\w-]{1,40}$/.test(r) || !/^\w[\w.-]{0,60}$/.test(n)) return send(400, 'bad name');
      const b = await body(q, 12e6);
      fs.mkdirSync(d, { recursive: true });
      if (fs.readdirSync(d).length > 200 || fs.readdirSync(path.dirname(d)).length > 200) return send(400, 'too many reports');
      fs.writeFileSync(path.join(d, n), b);
      return send(200, 'ok');
    }
    // The comparison site: many small files in one folder. Names with a hash never change, so they are kept
    const site = /^\/files\/lab\/((?:[\w-][\w.-]*\/){0,2}[\w-][\w.-]*)$/.exec(u.pathname);
    if (cfg.files && (u.pathname === '/files/lab' || u.pathname === '/files/lab/')) { s.writeHead(302, { location: (u.pathname.endsWith('/') ? '' : 'lab/') + 'index.html' }); return s.end(); }
    if (site && cfg.files) {
      const f = path.join(cfg.files, 'lab', site[1]), ext = site[1].split('.').pop().toLowerCase();
      const type = { html: 'text/html; charset=utf-8', css: 'text/css; charset=utf-8', js: 'text/javascript; charset=utf-8', json: 'application/json; charset=utf-8', csv: 'text/csv; charset=utf-8', bin: 'application/octet-stream', wasm: 'application/wasm', webp: 'image/webp', avif: 'image/avif', jpg: 'image/jpeg', png: 'image/png', svg: 'image/svg+xml', mp4: 'video/mp4' }[ext];
      if (!type || !fs.statSync(f, { throwIfNoEntry: false })?.isFile()) return send(404, 'not found');
      s.setHeader('X-Content-Type-Options', 'nosniff');
      s.setHeader('Access-Control-Allow-Origin', '*'); // its pages have no origin of their own (sandbox)
      if (ext === 'html' || ext === 'svg') {
        s.setHeader('Content-Security-Policy', "sandbox allow-scripts allow-downloads; default-src 'none'; img-src 'self' data: blob:; media-src 'self'; connect-src 'self'; font-src 'self'; worker-src 'self' blob:; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; base-uri 'none'; form-action 'none'");
        s.setHeader('Referrer-Policy', 'no-referrer');
      }
      return streamFile(q, s, f, type, null, /\.[0-9a-f]{8,}\.\w+$/.test(site[1]) ? 'public, max-age=31536000, immutable' : 'no-cache');
    }
    const m = /^\/files\/([\w.-]+)$/.exec(u.pathname);
    if (m && cfg.files && !m[1].startsWith('.')) {
      const f = path.join(cfg.files, m[1]);
      if (!fs.existsSync(f)) return send(404, 'not found');
      const ext = m[1].split('.').pop().toLowerCase();
      s.setHeader('X-Content-Type-Options', 'nosniff');
      // Only the offline report and the screen check are pages. Give their scripts an opaque origin
      // with no access to app storage, credentials or the sync API.
      if (['Film-Lab-2.html', 'Screen-Check.html'].includes(m[1])) {
        s.setHeader('Content-Security-Policy', "sandbox allow-scripts allow-downloads; default-src 'none'; img-src data: blob:; script-src 'unsafe-inline' 'wasm-unsafe-eval'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'");
        s.setHeader('Referrer-Policy', 'no-referrer');
        return streamFile(q, s, f, 'text/html; charset=utf-8', null);
      }
      const inlineTypes = { md: 'text/markdown; charset=utf-8', txt: 'text/plain; charset=utf-8', json: 'application/json; charset=utf-8', csv: 'text/csv; charset=utf-8', png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg', mp4: 'video/mp4' };
      if (Object.hasOwn(inlineTypes, ext)) return streamFile(q, s, f, inlineTypes[ext], null);
      const mime = ext === 'apk' ? 'application/vnd.android.package-archive' : 'application/octet-stream';
      return streamFile(q, s, f, mime, `attachment; filename="${m[1]}"`);
    }
    const f = path.join(web, u.pathname === '/' ? 'index.html' : path.normalize(decodeURIComponent(u.pathname)));
    if (!f.startsWith(web) || !fs.existsSync(f) || !fs.statSync(f).isFile()) return send(404, 'not found');
    send(200, fs.readFileSync(f), TY[f.split('.').pop()] || 'application/octet-stream');
  } catch (e) {
    console.log(isPublic ? 'public request' : q.url, e.message);
    if (!s.headersSent) send(500, 'error');
  }
}

function streamFile(q, s, filePath, contentType, disposition, cache = 'no-cache') {
  const st = fs.statSync(filePath);
  const size = st.size;
  q.socket?.setNoDelay?.(true);
  // The relay keeps a download open after the device has gone away. Three minutes without a byte moving ends it.
  s.setTimeout(180000, () => s.destroy());
  s.on('finish', () => q.socket?.setTimeout?.(0));
  // With these a download that was cut off goes on where it stopped, also when the system does the downloading for the app
  const tag = `"${size.toString(36)}-${Math.floor(st.mtimeMs).toString(36)}"`, changed = st.mtime.toUTCString();
  const base = { 'content-type': contentType, 'accept-ranges': 'bytes', 'cache-control': cache, etag: tag, 'last-modified': changed };
  if (disposition) base['content-disposition'] = disposition;
  const range = q.headers.range, only = q.headers['if-range'];
  if (range && (!only || only === tag || only === changed) && /^bytes=\d*-\d*$/.test(range)) {
    const [a, b] = range.slice(6).split('-');
    const start = a ? parseInt(a, 10) : Math.max(0, size - parseInt(b, 10));
    const end = b && a ? Math.min(size - 1, parseInt(b, 10)) : size - 1;
    if (isNaN(start) || isNaN(end) || start > end || start >= size) {
      s.writeHead(416, { 'content-range': `bytes */${size}` });
      return s.end();
    }
    s.writeHead(206, { ...base, 'content-range': `bytes ${start}-${end}/${size}`, 'content-length': end - start + 1 });
    if (q.method === 'HEAD') return s.end();
    return fs.createReadStream(filePath, { start, end, highWaterMark: 256 * 1024 }).pipe(s);
  }
  // pages carry their pictures as text, which packs a quarter smaller
  if (size > 1e4 && /^text\/|json/.test(contentType) && /\bgzip\b/.test(q.headers['accept-encoding'] || '') && q.method === 'GET') {
    s.writeHead(200, { ...base, etag: 'W/' + tag, 'content-encoding': 'gzip', vary: 'accept-encoding' });
    const f = fs.createReadStream(filePath, { highWaterMark: 256 * 1024 }), z = zlib.createGzip({ level: 5 });
    f.on('error', () => s.destroy()); s.on('close', () => f.destroy());
    return f.pipe(z).pipe(s);
  }
  s.writeHead(200, { ...base, 'content-length': size });
  if (q.method === 'HEAD') return s.end();
  return fs.createReadStream(filePath, { highWaterMark: 256 * 1024 }).pipe(s);
}

const privServer = http.createServer((q, s) => handle(q, s, false));
privServer.requestTimeout = 0;
privServer.setTimeout(0);
privServer.on('connection', sock => sock.setNoDelay(true));
privServer.listen(cfg.port || 8790, cfg.host, () => {
  console.log(`private http://${cfg.host}:${cfg.port || 8790}`);
});

if (cfg.publicPort) {
  const pubServer = http.createServer((q, s) => handle(q, s, true));
  pubServer.requestTimeout = 0;
  pubServer.setTimeout(0);
  pubServer.on('connection', sock => sock.setNoDelay(true));
  pubServer.listen(cfg.publicPort, '127.0.0.1', () => {
    console.log(`public-funnel http://127.0.0.1:${cfg.publicPort}/<token>`);
  });
}
