// Roll analysis on the mini PC, all with our own code and from the raw files: sensor dust and faulty pixels (tools/roll_sensor_cal.py),
// and the report on scanning, film and each photo (tools/roll_report.py).
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';

const home = os.homedir(), local = n => { const p = path.join(home, '.local', 'bin', n); return fs.existsSync(p) ? p : n; };
const toolsDir = new URL('./tools/', import.meta.url).pathname;
export const ENGINES = ['native'];
/** Buttons of apps before 4.1 that used to ask an AI. They get our own report now. */
const OLD = ['neon', 'astra', 'opus'];

export function analysis({ cfg, rollPaths, broadcast }) {
  const jobs = new Map();
  const cached = path.join(home, '.cache', 'lr-work', 'flab', 'v', 'bin', 'python');
  const python = cfg.python || (fs.existsSync(cached) ? cached : 'python3');
  const run = (cmd, { ms, line } = {}) => new Promise((resolve, reject) => {
    const c = spawn(cmd[0], cmd.slice(1), { env: { ...process.env, PATH: [path.join(home, '.local', 'bin'), path.dirname(process.execPath), process.env.PATH].join(':') }, stdio: ['ignore', 'pipe', 'pipe'] });
    let out = '', err = '', late = false;
    const timer = setTimeout(() => { late = true; c.kill('SIGTERM'); setTimeout(() => c.kill('SIGKILL'), 3000).unref(); }, ms);
    c.stdout.on('data', d => { if (out.length < 1e6) out += d; line?.(String(d)); });
    c.stderr.on('data', d => { if (err.length < 8000) err += d; });
    c.on('error', e => { clearTimeout(timer); reject(e); });
    c.on('close', code => { clearTimeout(timer); late ? reject(Error('took too long')) : code ? reject(Error((err || out).trim().slice(-400) || 'exit ' + code)) : resolve(out.trim()); });
  });
  const calFile = id => path.join(rollPaths(id).dir, 'sensorcal.json');
  /** measured with this version, on the raw files that are there now */
  function fresh(id) {
    try {
      const c = JSON.parse(fs.readFileSync(calFile(id), 'utf8'));
      const n = fs.readdirSync(rollPaths(id).rawDir).filter(f => /\.(raf|dng|arw|nef|cr2|cr3|orf|rw2)$/i.test(f)).length;
      return c.version === 2 && c.totalRaws === n ? c : null;
    } catch { return null; }
  }
  async function native(id) {
    const { dir } = rollPaths(id);
    if (!fresh(id)) {
      await run([python, '-I', path.join(toolsDir, 'roll_sensor_cal.py'), dir], { ms: 900e3 });
      broadcast({ type: 'sensorcal', id, updatedAt: Date.now() });
    }
    return JSON.parse(fs.readFileSync(calFile(id), 'utf8'));
  }
  const reportFile = id => path.join(rollPaths(id).dir, 'report.json');
  const report = id => { try { const r = JSON.parse(fs.readFileSync(reportFile(id), 'utf8')); return r.version === 2 && Array.isArray(r.rolls) ? r : null; } catch { return null; } };
  /** Is there a report on the raw files and the rolls that are there now? */
  function current(id) {
    try {
      const at = fs.statSync(reportFile(id)).mtimeMs, { rawDir, dir } = rollPaths(id), film = path.join(dir, 'orient.json');
      return !!report(id) && !!fresh(id) && fs.statSync(rawDir).mtimeMs <= at && (!fs.existsSync(film) || fs.statSync(film).mtimeMs <= at);
    } catch { return false; }
  }
  let line = Promise.resolve();                          // one album at a time: it reads every raw file
  function start(id, engine = 'native') {
    if (OLD.includes(engine)) engine = 'native';
    const { rawDir, dir } = rollPaths(id);
    if (!fs.existsSync(rawDir)) return { ok: false, code: 404, error: 'The originals of this roll are not on the mini PC yet.' };
    const now = jobs.get(id);
    if (now?.status === 'running') return { ok: true, code: 202, job: now };
    const job = { id, engine, status: 'running', startedAt: Date.now(), finishedAt: null, done: 0, of: 0, summary: '', error: null };
    const file = path.join(dir, 'analysis-job.json');
    const save = () => { try { fs.writeFileSync(file + '.tmp', JSON.stringify(job), { mode: 0o600 }); fs.renameSync(file + '.tmp', file); } catch {} broadcast({ type: 'analyze', id, engine, status: job.status, done: job.done, of: job.of, updatedAt: Date.now() }); };
    jobs.set(id, job);
    save();
    line = line.then(async () => {
      try {
        const cal = await native(id);
        let said = Date.now();
        await run([python, '-I', path.join(toolsDir, 'roll_report.py'), dir], { ms: 1800e3, line: t => {
          const m = /progress (\d+) (\d+)\s*$/.exec(t);
          if (m) { job.done = Number(m[1]); job.of = Number(m[2]); if (Date.now() - said > 3000) { said = Date.now(); save(); } }
        } });
        const r = report(id);
        if (!r) throw Error('The report could not be read.');
        job.summary = r.summary + '\n\n' + cal.summary;
        job.status = 'done';
      } catch (e) {
        job.status = 'error';
        job.error = String(e?.message || e).slice(-500);
      }
      job.finishedAt = Date.now();
      save();
    });
    return { ok: true, code: 202, job };
  }
  /** What an app shows. A report that is missing or out of date is started at once; an old one is shown meanwhile */
  function look(id) {
    const { rawDir } = rollPaths(id);
    if (!fs.existsSync(rawDir)) return { code: 404, body: { error: 'The originals of this roll are not on the mini PC yet.' } };
    const j = status(id), r = report(id), failed = j?.status === 'error' && Date.now() - (j.finishedAt || 0) < 60e3;
    if (!current(id) && !failed) start(id);
    const now = jobs.get(id), running = now?.status === 'running';
    let dust = null; try { const c = JSON.parse(fs.readFileSync(calFile(id), 'utf8')); dust = { spots: c.dust.length, worst: c.dust[0]?.drop || 0, pixels: c.hot.length, w: c.w, h: c.h, at: c.dust.slice(0, 200).map(d => [d.x, d.y, d.drop]) }; } catch {}
    return { code: r ? 200 : failed ? 500 : 202, body: { ...(r || {}), ...(dust && { dust }), running, ...(running && { done: now.done, of: now.of }), ...(failed && { error: j.error }) } };
  }
  function status(id) {
    const live = jobs.get(id); if (live) return live;
    try {
      const j = JSON.parse(fs.readFileSync(path.join(rollPaths(id).dir, 'analysis-job.json'), 'utf8'));
      if (j.status === 'running') { j.status = 'error'; j.error = 'The mini PC was restarted. Please run it again.'; }
      return j;
    } catch { return null; }
  }
  return { start, status, look, calibration: id => { try { const c = JSON.parse(fs.readFileSync(calFile(id), 'utf8')); return c.version === 2 ? c : null; } catch { return null; } } };
}
