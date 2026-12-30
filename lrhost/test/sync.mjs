// Two independent clients against a disposable copy of the actual server.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdirSync, mkdtempSync, readFileSync, writeFileSync, rmSync, statSync, utimesSync, unlinkSync } from 'node:fs';
import { tmpdir } from 'node:os';
import http from 'node:http';
import { createServer } from 'node:net';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

async function port() {
  const s = createServer().listen(0, '127.0.0.1');
  await once(s, 'listening');
  const p = s.address().port;
  s.close();
  await once(s, 'close');
  return p;
}

async function listening(proc, line) {
  let seen = '';
  for await (const d of proc.stdout.iterator({ destroyOnReturn: false })) if ((seen += d).includes(line)) return;
  throw Error('the server stopped: ' + seen);
}

test('phone ↔ tablet roll, edits and RAW handoff', { timeout: 15000 }, async t => {
  const dir = mkdtempSync(join(tmpdir(), 'negatives-sync-'));
  const cfg = { state: join(dir, 'state'), host: '127.0.0.1', port: await port(), publicPort: await port() };
  const file = join(dir, 'config.json');
  writeFileSync(file, JSON.stringify(cfg));
  const proc = spawn(process.execPath, [fileURLToPath(new URL('../serve.mjs', import.meta.url)), file]);
  t.after(async () => {
    if (proc.exitCode == null && proc.kill()) await once(proc, 'exit');
    rmSync(dir, { recursive: true, force: true });
  });
  proc.stderr.pipe(process.stderr);
  await listening(proc, cfg.publicPort ? 'public-funnel' : 'private');
  const prefix = 'http://127.0.0.1:' + cfg.publicPort;
  assert.equal((await fetch(prefix + '/sync/rolls')).status, 404);
  const name = 'Roll #1 + 影.RAF', other = 'B.RAF', id = 'test-01';
  const raw = Buffer.from([0, 1, 2, 255, 128, 17]);
  function client(base) {
    async function request(route, body) {
      const r = await fetch(base + '/sync/' + route, body ? { method: 'POST', body } : {});
      assert.equal(r.status, 200, route);
      return r;
    }
    const route = 'raw?' + new URLSearchParams({ roll: id, name });
    return {
      preferences: async values => (await request("preferences", JSON.stringify(values))).json(),
      save: async (photos, updatedAt) => (await request('roll?id=' + id, JSON.stringify({
        id, name: 'Film', updatedAt, nameUpdatedAt: 1, photos
      }))).json(),
      load: async () => (await (await request('rolls')).json()).rolls[0],
      upload: () => request(route, raw),
      download: async () => Buffer.from(await (await request(route)).arrayBuffer())
    };
  }
  const phone = client('http://127.0.0.1:' + cfg.port);
  const tablet = client(prefix + '/' + readFileSync(join(dir, 'token'), 'utf8').trim());
  const preset = 'preset.00000000-0000-0000-0000-000000000001';
  const settings = await phone.preferences({ [preset]: { updatedAt: 2, value: 'warm' } });
  const grid = await tablet.preferences({ 'editor.grid': { updatedAt: 3, value: 'Fine' } });
  assert.equal(grid[preset].value, 'warm');
  await phone.preferences({ [preset]: { updatedAt: 4 } });
  const final = await tablet.preferences(settings);
  assert.equal(final[preset].value, null);
  assert.equal(final['editor.grid'].value, 'Fine');
  const first = { updatedAt: 10, snap: 'edit A', rot: 1, turned: true, angle: 7.5, stretch: -12,
    versions: JSON.stringify([{ name: 'Daylight' }]), filmLab: JSON.stringify({ warmth: 6 }) };
  await phone.save({ [name]: first, [other]: { updatedAt: 10, rot: 0 } }, 10);
  await phone.upload();
  const duplicate = await fetch('http://127.0.0.1:' + cfg.port + '/sync/raw?' + new URLSearchParams({ roll: id, name }),
    { method: 'POST', body: 'wrong bytes' });
  assert.equal(duplicate.status, 409);
  const pulled = await tablet.load();
  assert.deepEqual(pulled.photos[name], { ...first, size: raw.length, hasRaw: true });
  assert.deepEqual(await tablet.download(), raw);
  // Different photos edited offline, followed by a stale reconnect.
  const next = { ...first, updatedAt: 30, rot: 2, snap: 'edit B', versions: null, filmLab: null };
  await tablet.save({ ...pulled.photos, [name]: next }, 30);
  await phone.save({ ...pulled.photos, [other]: { updatedAt: 20, rot: 3 } }, 20);
  const merged = await phone.load();
  assert.deepEqual(merged.photos[name], { ...next, size: raw.length, hasRaw: true });
  assert.equal(merged.photos[other].rot, 3);
  assert.deepEqual(merged, await tablet.load());
  assert.deepEqual(await phone.download(), raw);
  const folder = join(dir, 'sync', 'rolls', id);
  const meta = join(folder, 'meta.json');
  utimesSync(meta, 10, 10);
  const retry = await tablet.save(merged.photos, merged.updatedAt);
  assert.equal(retry.updatedAt, merged.updatedAt, 'retry must not look like a new edit');
  assert.equal(statSync(meta).mtimeMs, 10000, 'an identical retry must not rewrite metadata');
  await phone.save({ [name]: first }, 10);
  assert.equal(statSync(meta).mtimeMs, 10000, 'a stale edit must not rewrite metadata');

  // A different process can add or remove a RAW between requests.
  unlinkSync(join(folder, 'raw', name));
  writeFileSync(join(folder, 'raw', other), raw);
  const refreshed = await phone.save({ [name]: { updatedAt: 31, angle: -2 } }, 31);
  assert.equal(refreshed.photos[name].hasRaw, false);
  assert.equal(refreshed.photos[other].hasRaw, true);
  assert.equal(refreshed.photos[other].size, raw.length);
  assert.deepEqual(refreshed, await tablet.load());
});

/** the parts of a Fujifilm raw file the previews come from: header, JPEG with EXIF, small picture in its second directory */
function raf(thumb) {
  const tiff = Buffer.alloc(8 + 6 + 2 + 24 + 4);
  tiff.write('II*\0', 'latin1');
  tiff.writeUInt32LE(8, 4);
  tiff.writeUInt32LE(14, 10); // no entries, second directory at 14
  tiff.writeUInt16LE(2, 14);
  [[0x201, tiff.length], [0x202, thumb.length]].forEach(([tag, v], i) => {
    const o = 16 + 12 * i;
    tiff.writeUInt16LE(tag, o); tiff.writeUInt16LE(4, o + 2); tiff.writeUInt32LE(1, o + 4); tiff.writeUInt32LE(v, o + 8);
  });
  const jpeg = Buffer.concat([Buffer.from([0xff, 0xd8, 0xff, 0xe1, 0, 0]), Buffer.from('Exif\0\0'), tiff, thumb]);
  const head = Buffer.alloc(148);
  head.write('FUJIFILMCCD-RAW 0201', 'latin1');
  head.writeUInt32BE(148, 84);
  head.writeUInt32BE(jpeg.length, 88);
  return Buffer.concat([head, jpeg, Buffer.alloc(5000)]);
}

test('previews, deleted photos and the trash', { timeout: 15000 }, async t => {
  const dir = mkdtempSync(join(tmpdir(), 'negatives-sync-'));
  const cfg = { state: join(dir, 'state'), host: '127.0.0.1', port: await port() };
  writeFileSync(join(dir, 'config.json'), JSON.stringify(cfg));
  const proc = spawn(process.execPath, [fileURLToPath(new URL('../serve.mjs', import.meta.url)), join(dir, 'config.json')]);
  t.after(async () => {
    if (proc.exitCode == null && proc.kill()) await once(proc, 'exit');
    rmSync(dir, { recursive: true, force: true });
  });
  proc.stderr.pipe(process.stderr);
  await listening(proc, cfg.publicPort ? 'public-funnel' : 'private');
  const at = 'http://127.0.0.1:' + cfg.port + '/sync/';
  const post = async (p, body = '') => { const r = await fetch(at + p, { method: 'POST', body }); assert.equal(r.status, 200, p); return r.json(); };
  const get = async p => (await fetch(at + p)).json();
  const roll = (photos, updatedAt) => post('roll?id=r1', JSON.stringify({ id: 'r1', name: 'Film', updatedAt, nameUpdatedAt: 1, photos }));
  const thumb = Buffer.concat([Buffer.from([0xff, 0xd8]), Buffer.alloc(300, 7)]), original = raf(thumb);
  await roll({ 'A.RAF': { updatedAt: 5, snap: 'a' }, 'B.RAF': { updatedAt: 5, snap: 'b' } }, 5);
  await post('raw?roll=r1&name=A.RAF', original);
  await post('raw?roll=r1&name=B.RAF', 'not a raw file');
  assert.deepEqual(await get('previews?roll=r1'), { 'A.RAF': thumb.toString('base64') });
  assert.deepEqual(await get('previews?roll=r1&invert=1'), { 'A.RAF': thumb.toString('base64') });
  assert.deepEqual(await get('previews?roll=none'), {});
  const userThumb = Buffer.concat([Buffer.from([0xff, 0xd8, 0xff, 0xe0]), Buffer.alloc(180, 9)]);
  await post('thumb?roll=r1&name=A.RAF', userThumb);
  // a picture from a device is only shown for a photo that you edited yourself
  assert.deepEqual(await get('previews?roll=r1&invert=1'), { 'A.RAF': thumb.toString('base64') });
  await roll({ 'A.RAF': { updatedAt: 6, filmLab: 'x', rot: 1 } }, 6);
  assert.deepEqual(await get('previews?roll=r1&invert=1'), { 'A.RAF': userThumb.toString('base64') });
  const asked = await post('previews?roll=r1&invert=1', JSON.stringify({ have: {} }));
  assert.equal(asked.photos['A.RAF'].jpg, userThumb.toString('base64'));
  assert.equal(asked.photos['A.RAF'].tag[0], 'u');
  assert.deepEqual((await post('previews?roll=r1&invert=1', JSON.stringify({ have: { 'A.RAF': asked.photos['A.RAF'].tag, 'B.RAF': asked.photos['B.RAF']?.tag } }))).photos, {}, 'nothing twice');

  // turned by you: old apps do not say so, new ones do
  assert.equal((await get('rolls')).rolls[0].photos['A.RAF'].turned, true);
  assert.equal((await roll({ 'A.RAF': { updatedAt: 7, rot: 2, turned: false } }, 7)).photos['A.RAF'].turned, false);

  // names of the films in a roll: the newest win, and a device that knows nothing of them changes nothing
  const films = (films, filmsUpdatedAt) => post('roll?id=r1', JSON.stringify({ id: 'r1', name: 'Film', updatedAt: 7, nameUpdatedAt: 1, photos: {}, films, filmsUpdatedAt }));
  assert.deepEqual((await films({ 'A.RAF': ' Fujifilm 400 ', '../x': 'no', 'B.RAF': 7 }, 20)).films, { 'A.RAF': 'Fujifilm 400' });
  assert.deepEqual((await films({ 'A.RAF': 'old' }, 19)).films, { 'A.RAF': 'Fujifilm 400' });
  assert.deepEqual((await roll({}, 8)).films, { 'A.RAF': 'Fujifilm 400' });
  assert.deepEqual((await films({}, 21)).films, {});

  // one photo deleted on one device; an old copy from the other must not bring it back, a newer edit must
  await roll({ 'B.RAF': { updatedAt: 9, deletedAt: 9 } }, 9);
  let m = await roll({ 'B.RAF': { updatedAt: 5, snap: 'b' } }, 5);
  assert.equal(m.photos['B.RAF'].deletedAt, 9);
  m = await roll({ 'B.RAF': { updatedAt: 12, snap: 'c' } }, 12);
  assert.equal(m.photos['B.RAF'].deletedAt, undefined);
  assert.equal(m.photos['B.RAF'].snap, 'c');

  // a deleted roll: marked for the others, its originals and edits kept in the trash
  const { deletedAt } = await post('delete?id=r1');
  m = (await get('rolls')).rolls.find(r => r.id === 'r1');
  assert.equal(m.deletedAt, deletedAt);
  assert.equal(m.photos['A.RAF'].hasRaw, false);
  const bin = join(dir, 'sync', 'trash', 'r1-' + deletedAt);
  assert.deepEqual(readFileSync(join(bin, 'raw', 'A.RAF')), original);
  assert.equal(JSON.parse(readFileSync(join(bin, 'meta.json'), 'utf8')).photos['B.RAF'].snap, 'c');
  // the other device had newer edits: the roll lives on and wants its originals again
  m = await roll({ 'A.RAF': { updatedAt: deletedAt + 5, snap: 'late' } }, deletedAt + 5);
  assert.equal(m.deletedAt, undefined);
  assert.equal(m.photos['A.RAF'].hasRaw, false);
  await post('raw?roll=r1&name=A.RAF', original);

  // the self-test's roll leaves nothing
  await post('roll?id=synctest', JSON.stringify({ id: 'synctest', name: 'x', updatedAt: 1, photos: {} }));
  await post('delete?id=synctest');
  assert.equal((await get('rolls')).rolls.some(r => r.id === 'synctest'), false);

  // live SSE bus (/sync/events) pushes mid-edit roll updates immediately with X-Client-Id echo tag
  const ping = await get('ping');
  assert.equal(ping.sse, true);
  assert.equal(ping.sensorcal, true);
  const ac = new AbortController();
  const sseRes = await fetch(at + 'events', { headers: { Accept: 'text/event-stream', 'X-Client-Id': 'tablet-1' }, signal: ac.signal });
  assert.equal(sseRes.status, 200);
  const reader = sseRes.body.getReader();
  const dec = new TextDecoder();
  let buf = '', gotSyncEvt = null;
  const readUntil = async pred => {
    while (true) {
      const { value, done } = await reader.read();
      if (done) break;
      buf += dec.decode(value, { stream: true });
      for (const line of buf.split('\n')) {
        if (!line.startsWith('data: ')) continue;
        try { const obj = JSON.parse(line.slice(6)); if (pred(obj)) return obj; } catch {}
      }
    }
    return null;
  };
  await readUntil(o => o.ok === true);
  const postRes = await fetch(at + 'roll?id=live1', {
    method: 'POST',
    headers: { 'X-Client-Id': 'phone-1' },
    body: JSON.stringify({ id: 'live1', name: 'Live Roll', updatedAt: 100, nameUpdatedAt: 100, photos: { 'A.RAF': { updatedAt: 100, filmLab: '{"warmth":12}' } } })
  });
  assert.equal(postRes.status, 200);
  gotSyncEvt = await readUntil(o => o.type === 'roll' && o.id === 'live1');
  // an edit that is still going on: only its photo travels, both ways
  const send = (body, q = '') => fetch(at + 'roll?id=live1' + q, { method: 'POST', headers: { 'X-Client-Id': 'phone-1' }, body: JSON.stringify({ id: 'live1', ...body }) }).then(r => r.json());
  await send({ updatedAt: 101, photos: { 'B.RAF': { updatedAt: 101, snap: 'b' } } });
  buf = '';
  const answer = await send({ updatedAt: 102, photos: { 'A.RAF': { updatedAt: 102, snap: 'mid' } } }, '&part=1');
  assert.equal(answer.partial, true);
  assert.deepEqual(Object.keys(answer.photos), ['A.RAF']);
  const news = await readUntil(o => o.type === 'roll' && o.updatedAt === 102);
  assert.deepEqual(news.photos, ['A.RAF']);
  const some = await get('roll?id=live1&photo=A.RAF&photo=none');
  assert.equal(some.partial, true);
  assert.deepEqual(Object.keys(some.photos), ['A.RAF']);
  assert.equal(some.photos['A.RAF'].snap, 'mid');
  // the same again is not news, and an older edit changes nothing
  buf = '';
  await send({ updatedAt: 102, photos: { 'A.RAF': { updatedAt: 102, snap: 'mid' } } });
  await send({ updatedAt: 90, photos: { 'A.RAF': { updatedAt: 90, snap: 'late' } } });
  await send({ updatedAt: 103, photos: { 'B.RAF': { updatedAt: 103, snap: 'c' } } });
  assert.deepEqual((await readUntil(o => o.type === 'roll')).photos, ['B.RAF']);
  assert.equal((await get('roll?id=live1')).photos['A.RAF'].snap, 'mid');
  // Renaming changes the entire roll even when the list of edited photos is empty.
  buf = '';
  const renamed = await send({ name: 'Evening', nameUpdatedAt: 104, updatedAt: 104 });
  assert.equal(renamed.name, 'Evening');
  const renameEvent = await readUntil(o => o.type === 'roll' && o.updatedAt === 104);
  assert.equal(renameEvent.photos, undefined);
  await send({ name: 'Evening', nameUpdatedAt: 105, updatedAt: 105 });
  assert.equal((await get('roll?id=live1')).nameUpdatedAt, 105);
  // analysis: refuses what it does not know, and says so when there is nothing to measure
  assert.equal((await fetch(at + 'analyze?id=live1&engine=rm', { method: 'POST' })).status, 400);
  assert.equal((await fetch(at + 'analyze?id=live1', { method: 'POST' })).status, 404);
  assert.equal((await fetch(at + 'analyze?id=live1&engine=opus', { method: 'POST' })).status, 404, 'buttons of older apps still work');
  assert.equal((await fetch(at + 'report?id=live1')).status, 404);
  assert.equal((await fetch(at + 'report?id=../x')).status, 400);
  assert.equal((await fetch(at + 'sensorcal?id=live1')).status, 404);
  ac.abort();
  assert.equal(gotSyncEvt?.sender, 'phone-1');
  const single = await get('roll?id=live1');
  assert.equal(single.photos['A.RAF'].filmLab, '{"warmth":12}');
});

import { readdirSync } from 'node:fs';
import { connect } from 'node:net';
test('a disk that is almost full takes edits but no photos', { timeout: 15000 }, async t => {
  const dir = mkdtempSync(join(tmpdir(), 'negatives-sync-'));
  const cfg = { state: join(dir, 'state'), host: '127.0.0.1', port: await port(), keepFreeGB: 1e9 };
  writeFileSync(join(dir, 'config.json'), JSON.stringify(cfg));
  const raw = join(dir, 'sync', 'rolls', 'r1', 'raw');
  mkdirSync(raw, { recursive: true });
  writeFileSync(join(raw, 'A.RAF'), 'original');
  const half = join(raw, '.00000000-0000-0000-0000-000000000000.tmp'), busy = join(raw, '.00000000-0000-0000-0000-000000000001.tmp');
  writeFileSync(half, 'ori'); utimesSync(half, 10, 10);
  writeFileSync(busy, 'ori');
  const proc = spawn(process.execPath, [fileURLToPath(new URL('../serve.mjs', import.meta.url)), join(dir, 'config.json')]);
  t.after(async () => {
    if (proc.exitCode == null && proc.kill()) await once(proc, 'exit');
    rmSync(dir, { recursive: true, force: true });
  });
  proc.stderr.pipe(process.stderr);
  await listening(proc, 'private');
  assert.deepEqual(readdirSync(raw).sort(), ['.00000000-0000-0000-0000-000000000001.tmp', 'A.RAF']);
  // The app sends HTTP/1.0 and reads nothing before its last byte is out: the answer has to survive that
  const upload = name => new Promise((ok, no) => {
    const photo = Buffer.alloc(20e6, 7), s = connect(cfg.port, '127.0.0.1');
    let seen = '';
    s.on('error', no).on('close', () => ok(Number(seen.split(' ')[1])));
    s.on('data', d => { seen += d; });
    s.write(`POST /sync/raw?roll=r1&name=${name} HTTP/1.0\r\nHost: x\r\nContent-Length: ${photo.length}\r\n\r\n`);
    s.write(photo);
  });
  assert.equal(await upload('B.RAF'), 507);
  assert.equal(await upload('A.RAF'), 409, 'a photo that is there already is not a lack of space');
  assert.equal(readFileSync(join(raw, 'A.RAF'), 'utf8'), 'original');
  assert.equal(readdirSync(raw).length, 2);
  const r = await fetch('http://127.0.0.1:' + cfg.port + '/sync/roll?id=r1', { method: 'POST', body: JSON.stringify({ id: 'r1', updatedAt: 5, photos: { 'B.RAF': { updatedAt: 5, snap: 'b' } } }) });
  assert.equal((await r.json()).photos['B.RAF'].snap, 'b');
});

test('one cached scan gets new automatic curves without replacing its old print or edits',
  { skip: process.platform === 'win32', timeout: 15000 }, async t => {
    const { orientation } = await import('../orient.mjs');
    const dir = mkdtempSync(join(tmpdir(), 'negatives-one-scan-'));
    const name = 'A.RAF', id = 'single';
    const values = Array(40).fill(0);
    values[0] = 4;
    values[1] = values[2] = values[3] = values[5] = values[8] = values[17] = 1;
    values[22] = 0.1;
    // Match the line protocol of film_cli. No re-scan should be necessary.
    const line = [0, 0, 0, 1, 1, ...values].join(' ');
    writeFileSync(join(dir, 'film_cli'), `#!/bin/sh
read -r cmd || exit 1
[ "$cmd" = "film 1" ] || exit 1
read -r scan || exit 1
echo "${line}"
`, { mode: 0o700 });
    for (const f of ['orient_cli', 'orient.bin', name]) writeFileSync(join(dir, f), '');
    const cached = { size: 0, scan: true, of: 1, auto: 'previous', film: 0 };
    writeFileSync(join(dir, 'orient.json'), JSON.stringify({ version: 1, photos: { [name]: cached } }));
    const changed = Promise.withResolvers();
    const o = orientation({ cfg: { orient: dir, orientQuiet: 0 }, stateDir: dir, rollsDir: dir,
      rollPaths: () => ({ dir, rawDir: dir, thumbsDir: dir }), broadcast: changed.resolve });
    t.after(() => { o.stop(); rmSync(dir, { recursive: true, force: true }); });
    const timer = setTimeout(() => changed.reject(Error('No automatic print update')), 10000);
    t.after(() => clearTimeout(timer));
    o.check(id);
    assert.deepEqual((await changed.promise).photos, [name]);
    const p = o.add({ id, photos: { [name]: { filmLab: 'my edit' } } }).photos[name];
    assert.equal(p.auto, 'previous');
    assert.equal(p.auto4, values.slice(0, 31).join(' '));
    assert.equal(p.filmLab, 'my edit');
  });

test('originals take the fast route and never depend on it', { timeout: 30000 }, async t => {
  const dir = mkdtempSync(join(tmpdir(), 'negatives-fast-'));
  const cfg = { state: join(dir, 'state'), host: '127.0.0.1', port: await port(), publicPort: await port() };
  // stands in for cloudflared: its status page, and the tunnel that leads back to the public port
  let mode = 'works', through = 0;
  const seen = [];
  const tunnel = http.createServer((q, s) => {
    if (q.url === '/quicktunnel') return s.end(JSON.stringify({ hostname: mode === 'none' ? '' : 'http://127.0.0.1:' + tunnel.address().port }));
    seen.push(q.url);
    if (mode === 'dead') { s.statusCode = 530; return s.end('tunnel error'); }
    through++;
    http.get({ port: cfg.publicPort, host: '127.0.0.1', path: q.url, headers: { ...q.headers, 'cf-ray': 'x' } }, r => {
      s.writeHead(r.statusCode, r.headers);
      if (mode === 'cut' && !q.url.includes('name=ping')) { s.write('part'); return setTimeout(() => s.destroy(), 50); }
      r.pipe(s);
    });
  }).listen(0, '127.0.0.1');
  await once(tunnel, 'listening');
  cfg.fast = { status: 'http://127.0.0.1:' + tunnel.address().port, every: 150, patience: 100, rest: 1500 };
  writeFileSync(join(dir, 'config.json'), JSON.stringify(cfg));
  const proc = spawn(process.execPath, [fileURLToPath(new URL('../serve.mjs', import.meta.url)), join(dir, 'config.json')]);
  t.after(async () => {
    tunnel.closeAllConnections(); tunnel.close();
    if (proc.exitCode == null && proc.kill()) await once(proc, 'exit');
    rmSync(dir, { recursive: true, force: true });
  });
  proc.stderr.pipe(process.stderr);
  await listening(proc, 'fast route on');
  proc.stdout.resume();
  const token = readFileSync(join(dir, 'token'), 'utf8').trim(), pub = 'http://127.0.0.1:' + cfg.publicPort, home = pub + '/' + token;
  // whoever holds the key can ask for the address that stays the same; a temporary one is never given out as that
  const pinged = async () => (await (await fetch(home + '/sync/ping')).json()).home;
  assert.equal(await pinged(), undefined);
  writeFileSync(join(dir, 'Negatives-connection.txt'), `Address:\nhttps://a-b.trycloudflare.com/${token}\n`);
  assert.equal(await pinged(), undefined);
  writeFileSync(join(dir, 'Negatives-connection.txt'), `Address:\nhttps://box.example.net/${token}/\nhttp://10.0.0.1:1\n`);
  assert.equal(await pinged(), 'https://box.example.net/' + token);
  assert.equal((await (await fetch('http://127.0.0.1:' + cfg.port + '/sync/ping')).json()).home, undefined);
  const names = ['A 影 #1.RAF', 'B.RAF', 'C.RAF', 'D.RAF', 'E.RAF', 'F.RAF', 'G.RAF'], raw = Buffer.from('raw bytes of one photo');
  const at = (base, name) => base + '/sync/raw?' + new URLSearchParams({ roll: 'r1', name });
  for (const n of names) assert.equal((await fetch(at(home, n), { method: 'POST', body: raw })).status, 200);
  const get = async (url, o) => { const r = await fetch(url, o); return { status: r.status, to: r.headers.get('location'), body: Buffer.from(await r.arrayBuffer()) }; };
  const wait = ms => new Promise(r => setTimeout(r, ms));

  // a device that knows nothing about this still gets its photo, through the tunnel
  through = 0;
  assert.deepEqual((await get(at(home, names[0]))).body, raw);
  assert.equal(through >= 1, true);
  assert.equal(seen.some(u => u.includes(token)), false, 'the secret must never go through the tunnel');
  // asking twice means it did not arrive, so then it comes from here; another device is not held back by that
  assert.equal((await get(at(home, names[0]), { redirect: 'manual' })).status, 200);
  assert.equal((await get(at(home, names[0]), { redirect: 'manual', headers: { 'user-agent': 'tablet' } })).status, 307);

  // the link opens that photo and nothing else
  const link = (await get(at(home, names[1]), { redirect: 'manual' })).to, tail = link.slice(link.indexOf('/fast/'));
  assert.equal((await get(pub + tail)).status, 200);
  for (const bad of [tail.replace('B.RAF', 'C.RAF'), tail.replace('r1', 'r2'), tail.replace(/until=\d/, 'until=9'), tail.replace(/fast\/./, 'fast/'), '/fast/', '/fast/x?name=ping', '/fast/%zz'])
    assert.equal((await get(pub + bad)).status, 404, bad);
  assert.equal((await fetch(pub + tail, { method: 'POST', body: 'x' })).status, 404);
  // half a photo goes on where it stopped, unless it is another photo by now
  const whole = await fetch(pub + tail), tag = whole.headers.get('etag');
  await whole.arrayBuffer();
  const part = (range, only) => fetch(pub + tail, { headers: { range, 'if-range': only } }).then(async r => [r.status, r.headers.get('content-range'), await r.text()]);
  assert.deepEqual(await part('bytes=4-', tag), [206, `bytes 4-${raw.length - 1}/${raw.length}`, String(raw.subarray(4))]);
  assert.deepEqual(await part('bytes=4-', whole.headers.get('last-modified')), [206, `bytes 4-${raw.length - 1}/${raw.length}`, String(raw.subarray(4))]);
  assert.deepEqual(await part('bytes=4-', '"other"'), [200, null, String(raw)]);
  assert.equal((await part(`bytes=${raw.length}-`, tag))[0], 416);
  // at home, on the private address, nothing is sent away
  assert.equal((await get(at('http://127.0.0.1:' + cfg.port, names[2]), { redirect: 'manual' })).status, 200);

  // the tunnel cuts a photo off: asking again gives the whole photo from here
  mode = 'cut';
  await assert.rejects(get(at(home, names[3])));
  assert.deepEqual(await get(at(home, names[3]), { redirect: 'manual' }), { status: 200, to: null, body: raw });
  // with a part of the photo in hand the device may take the fast route again, but not for ever
  mode = 'works';
  const half = { redirect: 'manual', headers: { 'user-agent': 'half', range: 'bytes=4-' } };
  assert.equal((await get(at(home, names[3]), { headers: { 'user-agent': 'half' } })).status, 200);
  for (let i = 0; i < 2; i++) {
    const r = await get(at(home, names[3]), half);
    assert.equal(r.status, 307);
    assert.deepEqual((await get(r.to, { headers: { range: 'bytes=4-' } })).body, raw.subarray(4));
  }
  assert.deepEqual(await get(at(home, names[3]), half), { status: 206, to: null, body: raw.subarray(4) });
  // it dies without a word: the first try fails, the second does not, and soon nobody is sent there at all
  mode = 'dead';
  const first = await get(at(home, names[4]));
  if (first.status !== 200) assert.equal((await get(at(home, names[4]))).status, 200);
  await wait(400);
  assert.equal((await get(at(home, names[5]), { redirect: 'manual' })).status, 200);
  // it comes back
  mode = 'works';
  await wait(400);
  const later = { redirect: 'manual', headers: { 'user-agent': 'later' } };
  assert.equal((await get(at(home, names[5]), later)).status, 307);
  // a network that blocks the tunnel: three photos nobody came for, then all of them come from here
  await get(at(home, names[6]), later);
  await get(at(home, names[2]), later);
  await wait(250);
  assert.equal((await get(at(home, names[1]), later)).status, 200);
});

test('the roll report: made when asked for, kept, made again when the roll changes, and an error is said once', { timeout: 20000, skip: process.platform === 'win32' }, async t => {
  const { analysis } = await import('../analyze.mjs');
  const dir = mkdtempSync(join(tmpdir(), 'negatives-report-')), rawDir = join(dir, 'raw');
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  mkdirSync(rawDir); writeFileSync(join(rawDir, 'A.RAF'), 'x');
  // stands in for python: which tool it is asked for, and what that one writes
  const python = join(dir, 'python'), say = s => writeFileSync(python, s, { mode: 0o755 });
  const works = `#!/bin/sh
echo "$2" >> "${dir}/calls"
case "$2" in
  *sensor_cal.py) echo '{"version":2,"totalRaws":'$(ls "$3/raw" | wc -l)',"summary":"Dust: none.","dust":[{"x":1,"y":2,"drop":3}],"hot":[],"w":9,"h":9}' > "$3/sensorcal.json";;
  *) echo "progress 1 2"; sleep 0.2; echo "progress 2 2"; echo '{"version":2,"rolls":[],"todo":[],"setup":[],"summary":"All sharp."}' > "$3/report.json";;
esac
`;
  say(works);
  const events = [], a = analysis({ cfg: { python }, rollPaths: () => ({ dir, rawDir }), broadcast: e => events.push(e) });
  const settle = async () => { for (let i = 0; i < 200 && a.status('r')?.status === 'running'; i++) await new Promise(r => setTimeout(r, 25)); };
  const first = a.look('r');
  assert.equal(first.code, 202); assert.equal(first.body.running, true);
  assert.equal(a.start('r', 'opus').job, a.status('r'), 'a second request joins the first');
  await settle();
  assert.equal(a.status('r').summary, 'All sharp.\n\nDust: none.');
  assert.equal(events.at(-1).status, 'done');
  const seen = a.look('r');
  assert.equal(seen.code, 200); assert.equal(seen.body.running, false); assert.deepEqual(seen.body.dust.at, [[1, 2, 3]]);
  assert.equal(readFileSync(join(dir, 'calls'), 'utf8').trim().split('\n').length, 2, 'looking again measures nothing');
  // a new photo: the old report is shown while the new one is made
  await new Promise(r => setTimeout(r, 20));
  writeFileSync(join(rawDir, 'B.RAF'), 'x');
  const again = a.look('r');
  assert.equal(again.code, 200); assert.equal(again.body.running, true); assert.equal(again.body.summary, 'All sharp.');
  await settle();
  assert.equal(a.look('r').body.running, false);
  // broken: said once, not tried over and over
  say('#!/bin/sh\necho "no module named numpy" >&2\nexit 1\n');
  writeFileSync(join(dir, 'report.json'), '{"version":2,'); writeFileSync(join(rawDir, 'C.RAF'), 'x');
  a.look('r'); await settle();
  const bad = a.look('r');
  assert.equal(bad.code, 500); assert.match(bad.body.error, /numpy/); assert.equal(bad.body.running, false);
});
