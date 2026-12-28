// Roll analysis on the mini PC: sensor dust and faulty pixels with our own code, and on request an opinion from an AI
// command line tool. Those tools get numbers and nothing else: no file access, an empty folder, one at a time.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';

const home = os.homedir(), local = n => { const p = path.join(home, '.local', 'bin', n); return fs.existsSync(p) ? p : n; };
const toolsDir = new URL('./tools/', import.meta.url).pathname;
export const ENGINES = ['native', 'neon', 'astra', 'opus'];

export function analysis({ cfg, rollPaths, broadcast }) {
  const jobs = new Map(); let ai = null;
  const cached = path.join(home, '.cache', 'lr-work', 'flab', 'v', 'bin', 'python');
  const python = cfg.python || (fs.existsSync(cached) ? cached : 'python3');
  // the question goes in through stdin, except for agy, which only takes it as an argument
  const cmds = {
    neon: [local('agy'), '--mode', 'plan', '--sandbox', '--disable-slash-commands', '-p'],
    astra: [local('codex'), 'exec', '--sandbox', 'read-only', '--skip-git-repo-check', '--ephemeral', '-'],
    opus: [local('claude'), '-p', '--model', 'opus', '--tools', '', '--strict-mcp-config', '--no-session-persistence'],
    ...cfg.aiEngines,
  };
  const run = (cmd, { input, ms, cwd } = {}) => new Promise((resolve, reject) => {
    const c = spawn(cmd[0], cmd.slice(1), { cwd, env: { ...process.env, PATH: [path.join(home, '.local', 'bin'), path.dirname(process.execPath), process.env.PATH].join(':') }, stdio: [input === undefined ? 'ignore' : 'pipe', 'pipe', 'pipe'] });
    let out = '', err = '', late = false;
    const timer = setTimeout(() => { late = true; c.kill('SIGTERM'); setTimeout(() => c.kill('SIGKILL'), 3000).unref(); }, ms);
    c.stdout.on('data', d => { if (out.length < 4e6) out += d; });
    c.stderr.on('data', d => { if (err.length < 8000) err += d; });
    c.on('error', e => { clearTimeout(timer); reject(e); });
    c.on('close', code => { clearTimeout(timer); late ? reject(Error('took too long')) : code ? reject(Error((err || out).trim().slice(-400) || 'exit ' + code)) : resolve(out.trim()); });
    if (input !== undefined) { c.stdin.on('error', () => {}); c.stdin.end(input); }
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
  function question(c) {
    const rows = (c.frames || []).slice(0, 80).map((f, i) => [i + 1, f.clip, ...f.base, ...f.mid].join(' ')).join('\n');
    return `You advise a photographer who scans colour negative film with a Fujifilm X-T4 and a macro lens. All you have are these measurements; there are no files to open and no tools to use. Do not guess at anything the numbers do not show.

${c.summary}

One line per scan, from the raw sensor, 1 = sensor full: number, percent of clipped pixels, brightest 0.5% (near the bare film base) R G B, middle R G B.
${rows}

In at most 5 short bullets, in plain English: which scans stand out and why, whether the scanning exposure should change and by how many stops, whether the film base looks like one film or several, and what to check by hand. Refer to scans by number.`;
  }
  function start(id, engine) {
    const { rawDir } = rollPaths(id);
    if (!fs.existsSync(rawDir)) return { ok: false, code: 404, error: 'The originals of this roll are not on the mini PC yet.' };
    const now = jobs.get(id);
    if (now?.status === 'running') return { ok: true, code: 202, job: now };
    if (engine !== 'native' && ai) return { ok: false, code: 429, error: 'Another review is still running. Try again in a minute.' };
    const job = { id, engine, status: 'running', startedAt: Date.now(), finishedAt: null, summary: '', error: null };
    const file = path.join(rollPaths(id).dir, 'analysis-job.json');
    const save = () => { try { fs.writeFileSync(file + '.tmp', JSON.stringify(job), { mode: 0o600 }); fs.renameSync(file + '.tmp', file); } catch {} broadcast({ type: 'analyze', id, engine, status: job.status, updatedAt: Date.now() }); };
    jobs.set(id, job);
    if (engine !== 'native') ai = job;
    save();
    (async () => {
      let empty;
      try {
        const cal = await native(id);
        job.summary = cal.summary;
        if (engine !== 'native') {
          empty = fs.mkdtempSync(path.join(os.tmpdir(), 'negatives-review-'));
          const cmd = cmds[engine], text = question(cal);
          const said = path.basename(cmd[0]) === 'agy' ? await run([...cmd, text], { ms: 240e3, cwd: empty }) : await run(cmd, { input: text, ms: 240e3, cwd: empty });
          if (!said) throw Error('No answer came back.');
          job.summary += '\n\n' + { neon: 'Neon', astra: 'Astra', opus: 'Opus' }[engine] + ':\n' + said.slice(0, 6000);
        }
        job.status = 'done';
      } catch (e) {
        job.status = 'error';
        const why = String(e?.message || e), who = { neon: 'Neon', astra: 'Astra', opus: 'Opus' }[engine];
        job.error = who && /authenticat|log ?in|sign ?in|unauthorized|401/i.test(why) ? `${who} is not signed in on the mini PC. Run “${path.basename(cmds[engine][0])}” there once and sign in.` : why.slice(0, 500);
      }
      if (empty) fs.rmSync(empty, { recursive: true, force: true });
      if (ai === job) ai = null;
      job.finishedAt = Date.now();
      save();
    })();
    return { ok: true, code: 202, job };
  }
  function status(id) {
    const live = jobs.get(id); if (live) return live;
    try {
      const j = JSON.parse(fs.readFileSync(path.join(rollPaths(id).dir, 'analysis-job.json'), 'utf8'));
      if (j.status === 'running') { j.status = 'error'; j.error = 'The mini PC was restarted. Please run it again.'; }
      return j;
    } catch { return null; }
  }
  return { start, status, calibration: id => { try { const c = JSON.parse(fs.readFileSync(calFile(id), 'utf8')); return c.version === 2 ? c : null; } catch { return null; } } };
}
