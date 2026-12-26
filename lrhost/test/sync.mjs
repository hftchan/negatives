// Two independent clients against a disposable copy of the actual server.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtempSync, readFileSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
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
  await once(proc.stdout, 'data');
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
  const first = { updatedAt: 10, snap: 'edit A', rot: 1, angle: 7.5, stretch: -12,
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
  const retry = await tablet.save(merged.photos, merged.updatedAt);
  assert.equal(retry.updatedAt, merged.updatedAt, 'retry must not look like a new edit');
});
