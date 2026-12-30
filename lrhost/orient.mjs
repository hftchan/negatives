// Which way up every photo is, and its small positive for the grids: worked out here once, in the background, for all your devices.
// The looking itself is native/c/orient.c (the devices have the same code for when they are offline); without its program or weights this stays off.
// With film_cli (Film Lab 2) next to it, the small positives are real prints, learned from the whole roll, and the photos are sorted by the film they are on.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { embeddedPicture, saveJpeg } from './preview.mjs';

const VERSION = 1;
const QUIET = 60e3; // a roll is learned when no photo has come in for this long
export function orientation({ cfg, stateDir, rollsDir, rollPaths, broadcast }) {
  const dir = cfg.orient || path.join(stateDir, 'orient'), program = path.join(dir, 'orient_cli'), weights = path.join(dir, 'orient.bin'), lab = path.join(dir, 'film_cli');
  const on = fs.existsSync(program) && fs.existsSync(weights), prints = on && fs.existsSync(lab), quiet = cfg.orientQuiet ?? QUIET;
  const known = new Map(), waiting = [];
  let busy = false, stopped = false;

  /** one long-running program: a line in, a line (or lines) out */
  function helper(...cmd) {
    let child = null, answers = [];
    const ask = (line, lines = 1) => {
      if (!child) {
        const c = child = spawn('nice', ['-n', '15', ...cmd], { stdio: ['pipe', 'pipe', 'ignore'] });
        let text = '';
        const over = () => { if (child !== c) return; child = null; const l = answers; answers = []; l.forEach(a => a.no(Error('the helper program stopped'))); };
        c.on('error', over);
        c.on('exit', over);
        c.stdin.on('error', () => {});
        c.stdout.on('data', d => {
          text += d;
          for (let i; (i = text.indexOf('\n')) >= 0; text = text.slice(i + 1)) { const a = answers[0]; if (!a) continue; a.got.push(text.slice(0, i)); if (a.got.length === a.lines) { answers.shift(); a.ok(a.lines === 1 ? a.got[0] : a.got); } }
        });
        c.unref(); c.stdin.unref?.(); c.stdout.unref?.();
      }
      return new Promise((ok, no) => { answers.push({ ok, no, lines, got: [] }); child.stdin.write(line + '\n'); });
    };
    return { ask, stop: () => child?.kill() };
  }
  const looker = helper(program, weights), film = helper(lab), ask = looker.ask;
  const file = id => path.join(rollPaths(id).dir, 'orient.json');
  function read(id) {
    let r = known.get(id);
    if (!r) {
      try { r = JSON.parse(fs.readFileSync(file(id), 'utf8')); } catch {}
      if (r?.version !== VERSION || !r.photos) r = { version: VERSION, photos: {} };
      known.set(id, r);
    }
    return r;
  }
  function write(id) {
    if (!fs.existsSync(rollPaths(id).dir)) return; // deleted meanwhile
    fs.writeFileSync(file(id) + '.tmp', JSON.stringify(read(id)), { mode: 0o600 });
    fs.renameSync(file(id) + '.tmp', file(id));
  }
  /** Turns the negative into the small positive: { w, h, rgb } cut to the picture, and with look the four chances (natural logs) for 0...3 turns to the right */
  async function positive(raw, look) {
    if (!on) return null;
    const p = await embeddedPicture(raw);
    if (!p) return null;
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'negatives-orient-')), a = path.join(tmp, 'a.ppm'), b = path.join(tmp, 'b.ppm');
    try {
      const head = Buffer.from(`P6\n${p.w} ${p.h}\n255\n`, 'latin1');
      await fs.promises.writeFile(a, Buffer.concat([head, p.rgb]));
      const n = (await ask(`${look ? '-n' : '-p'} ${a}\t${b}`)).split(' ').map(Number);
      if (n.length !== 8 || n.some(x => !Number.isFinite(x))) return null;
      const rgb = (await fs.promises.readFile(b)).subarray(head.length), box = [Math.round(n[4] * p.w), Math.round(n[5] * p.h), Math.round(n[6] * p.w), Math.round(n[7] * p.h)];
      const w = box[2] - box[0], h = box[3] - box[1], cut = Buffer.allocUnsafe(w * h * 3);
      for (let y = 0; y < h; y++) rgb.copy(cut, y * w * 3, ((y + box[1]) * p.w + box[0]) * 3, ((y + box[1]) * p.w + box[2]) * 3);
      return { w, h, rgb: cut, look: look ? n.slice(0, 4) : null, box: n.slice(4) };
    } finally { fs.rmSync(tmp, { recursive: true, force: true }); }
  }
  const scanFile = (id, n) => path.join(rollPaths(id).dir, 'film', n + '.scan');
  const usable = f => !/[\t\n\r]/.test(f);
  /** Learns the film(s) of a roll from all its photos, says which film each is on, and makes the real print of those that have none. true: something changed */
  async function develop(id, names, news) {
    const { rawDir, thumbsDir } = rollPaths(id), r = read(id), all = names.filter(n => r.photos[n]?.scan);
    if (!all.length) return;
    for (const n of all) if (r.photos[n].time === undefined) r.photos[n].time = await scannedAt(path.join(rawDir, n));
    const reply = await film.ask(`film ${all.length}\n${all.map(n => `${r.photos[n].camera || 0}${r.photos[n].time ? '@' + r.photos[n].time : ''} ${scanFile(id, n)}`).join('\n')}`, all.length);
    const lines = Array.isArray(reply) ? reply : [reply];
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'negatives-film-')), pic = path.join(tmp, 'a.pic'), out = path.join(tmp, 'a.ppm');
    try {
      for (let i = 0; i < all.length && !stopped; i++) {
        const n = all[i], p = r.photos[n], v = lines[i].split(' '), group = Number(v[0]), edge = v.slice(1, 5).map(Number), values = v.slice(5);
        if (![36, 40].includes(values.length) || ![group, ...edge, ...values.map(Number)].every(Number.isFinite)) continue;
        const recipe = (values.slice(31).every(x => Number(x) === 0) ? values.slice(0, 31) : values).join(' ');
        // Older devices still use their original automatic prints. Send the new
        // roll fit alongside them, even for a device with just one local RAF.
        const current = Number(values[0]) === 4;
        if (p.film !== group || (current && p.auto4 !== recipe)) {
          p.film = group;
          if (current) p.auto4 = recipe;
          news(n);
        }
        // learned from few photos before, and many more now: print it again. Also when the small picture no longer looks like what the photo opens with
        if ((p.auto || (current && p.of)) && !(p.of < 12 && all.length >= 2 * p.of) && !(current && differs(p.shown, recipe))) continue;
        try {
          const raw = path.join(rawDir, n);
          if (!(await film.ask(`scan ${raw}\t${out}\t${pic}`)).startsWith('ok')) continue;
          const size = (await film.ask(`draw ${pic}\t${out}\t${values.join(' ')}`)).split(' ');
          if (size[0] !== 'ok') continue;
          const w = Number(size[1]), h = Number(size[2]), ppm = await fs.promises.readFile(out), rgb = ppm.subarray(ppm.length - w * h * 3), b = trim(p.box, edge);
          const x0 = Math.round(b[0] * w), y0 = Math.round(b[1] * h), cw = Math.round(b[2] * w) - x0, ch = Math.round(b[3] * h) - y0, cut = Buffer.allocUnsafe(cw * ch * 3);
          for (let y = 0; y < ch; y++) rgb.copy(cut, y * cw * 3, ((y + y0) * w + x0) * 3, ((y + y0) * w + x0 + cw) * 3);
          if (!await saveJpeg({ w: cw, h: ch, rgb: cut }, thumbsDir, n)) continue;
          if (!current) p.auto = recipe;
          else p.shown = recipe;
          p.of = all.length;
          news(n);
        } catch (e) { console.log('film', id, n, e.message); if (!fs.existsSync(rollPaths(id).dir)) return; }
      }
    } finally { fs.rmSync(tmp, { recursive: true, force: true }); }
  }
  /** the film edge and densities of one photo, kept: 11 KB */
  async function measure(id, n, raw, p) {
    const to = scanFile(id, n);
    p.scan = false;
    if (!usable(raw)) return;
    fs.mkdirSync(path.dirname(to), { recursive: true });
    const a = (await film.ask(`scan ${raw}\t${to}\t/dev/null`).catch(() => 'error')).split(' ');
    if (a[0] === 'ok') { p.scan = true; p.camera = Number(a[3]) || 0; }
  }
  const later = new Map();
  function queue(id, wait) {
    const ids = id ? [id] : fs.existsSync(rollsDir) ? fs.readdirSync(rollsDir) : [];
    for (const i of ids) if (!waiting.includes(i) && (!id || i !== 'synctest')) waiting.push(i);
    setTimeout(() => work().catch(e => { busy = false; console.log('orientation', e.message); }), wait).unref();
  }
  async function work() {
    if (busy || !on) return;
    busy = true;
    while (waiting.length && !stopped) {
      const id = waiting.shift(), { rawDir, thumbsDir } = rollPaths(id);
      let fresh = [], sent = Date.now(), measured = 0;
      const tell = () => { if (!fresh.length) return; write(id); for (let i = 0; i < fresh.length; i += 40) broadcast({ type: 'roll', id, updatedAt: Date.now(), sender: '', photos: fresh.slice(i, i + 40) }); fresh = []; sent = Date.now(); };
      let names = [];
      try { names = fs.readdirSync(rawDir).filter(n => !n.startsWith('.') && /\.raf$/i.test(n)).sort(); } catch {}
      for (const n of names) {
        if (stopped) break;
        const raw = path.join(rawDir, n), r = read(id);
        let size; try { size = fs.statSync(raw).size; } catch { continue; }
        const had = r.photos[n]?.size === size ? r.photos[n] : null;
        if (had && (!prints || had.scan !== undefined)) continue;
        if (had) { await measure(id, n, raw, had); if (++measured % 20 === 0) write(id); continue; }
        try {
          const p = await positive(raw, true);
          if (p) await saveJpeg(p, thumbsDir, n);
          r.photos[n] = { size, look: p ? p.look.map(x => Math.round(x * 1e3) / 1e3) : null, ...(p && { box: p.box }) };
          if (prints) await measure(id, n, raw, r.photos[n]);
          fresh.push(n);
        } catch (e) { console.log('orientation', id, n, e.message); if (stopped) break; r.photos[n] = { size, look: null }; }
        if (Date.now() - sent > 15000) tell();
      }
      if (measured) write(id);
      tell();
      if (prints && !stopped && names.length) {
        // still coming in? Then later: the whole roll teaches more than its first photos
        let last = 0;
        for (const n of names) last = Math.max(last, fs.statSync(path.join(rawDir, n), { throwIfNoEntry: false })?.ctimeMs || 0);
        const wait = last + quiet - Date.now();
        if (wait > 0 && wait <= quiet) { clearTimeout(later.get(id)); later.set(id, setTimeout(() => { later.delete(id); queue(id, 0); }, wait + 200).unref()); }
        else await develop(id, names, n => { if (!fresh.includes(n)) fresh.push(n); if (Date.now() - sent > 15000) tell(); }).catch(e => console.log('film', id, e.message));
        tell();
      }
    }
    busy = false;
  }
  return {
    on, positive,
    /** look at what is new in this roll, or in all of them */
    check(id) {
      if (on) queue(id, id ? 1500 : 3000);
    },
    /** the roll as the devices get it: with what was seen in each photo */
    add(m) {
      if (!m || !on) return m;
      const seen = read(m.id).photos, photos = {};
      for (const [n, p] of Object.entries(m.photos)) { const { look, film, auto, auto4 } = seen[n] || {}; photos[n] = { ...p, ...(look && { look }), ...(film !== undefined && { film }), ...(auto && { auto }), ...(auto4 && { auto4 }) }; }
      return { ...m, photos };
    },
    forget(id) { known.delete(id); },
    stop() { stopped = true; looker.stop(); film.stop(); for (const t of later.values()) clearTimeout(t); },
  };
}

/** Would these two prints look different? A photo more on the roll moves every number a little, and that is not worth printing the whole roll again */
function differs(a, b) {
  if (!a) return true;
  const x = a.split(' ').map(Number), y = b.split(' ').map(Number);
  for (let i = 0; i < 40; i++) if (Math.abs((x[i] || 0) - (y[i] || 0)) > (i > 3 && i < 12 ? .012 : .03)) return true;
  return false;
}

/** When a photo was scanned, in seconds by the camera's clock. The pause while the next roll is loaded helps to tell rolls apart. 0: not known */
async function scannedAt(file) {
  let f;
  try {
    f = await fs.promises.open(file);
    const { buffer, bytesRead } = await f.read(Buffer.alloc(131072), 0, 131072, 0), s = buffer.toString('latin1', 0, bytesRead), at = s.indexOf('Exif\0\0');
    const d = at < 0 ? null : /(\d{4}):(\d\d):(\d\d) (\d\d):(\d\d):(\d\d)\0/.exec(s.slice(at));
    return d ? Date.UTC(+d[1], d[2] - 1, +d[3], +d[4], +d[5], +d[6]) / 1000 : 0;
  } catch { return 0; } finally { await f?.close(); }
}
/** what of the picture to show: inside the box that was found by looking and inside the film edge that was measured */
function trim(box, edge) {
  const b = box || [0, 0, 1, 1], c = [Math.max(b[0], edge[0]), Math.max(b[1], edge[1]), Math.min(b[2], edge[2]), Math.min(b[3], edge[3])];
  return c[2] - c[0] > .5 * (b[2] - b[0]) && c[3] - c[1] > .5 * (b[3] - b[1]) ? c : b;
}

const SLIDERS = /\["(?:Exposure2012|Contrast2012|Highlights2012|Shadows2012|Whites2012|Blacks2012|Clarity2012|Texture|Dehaze|Vibrance|Saturation|LuminanceSmoothing|(?:Hue|Saturation|Luminance)Adjustment\w*|SplitToning(?:Shadow|Highlight)Saturation|ColorGrade(?:Midtone|Global)Sat|PostCropVignetteAmount|GrainAmount)"\]=(-?[\d.e+-]+)/g;
/** Has this photo light or colour edits of its own? Until then the grids show the automatic positive. The short version of no_touched in orient.c */
export function ownLook(p) {
  if (!p) return false;
  if (p.filmLab) return true;
  if (typeof p.snap !== 'string') return false;
  for (const [, c] of p.snap.matchAll(/\["ToneCurvePV2012\w*"\]=\{([^}]*)\}/g)) {
    const v = []; c.split(',').filter(Boolean).forEach((t, i) => { const m = /^\[(\d+)\]=(.*)$/.exec(t); v[m ? m[1] - 1 : i] = Number(m ? m[2] : t); });
    if (v.length && String(v) !== '0,0,255,255') return true;
  }
  return /\["ConvertToGrayscale"\]=true/.test(p.snap) || [...p.snap.matchAll(SLIDERS)].some(m => Number(m[1]) !== 0);
}
