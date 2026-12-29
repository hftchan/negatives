// Clean-room rough-positive contact-sheet thumbnail generator for synced film negatives.
// Extracts the camera JPEG inside a RAW file, resizes to 480 px, and applies Beer-Lambert optical density
// inversion + smart film-holder border exclusion + RA-4 print curve so users can browse a positive contact
// sheet before choosing which 30 MB RAW files to download.
import fs from 'node:fs';
import path from 'node:path';
import { execFile } from 'node:child_process';

function runMagick(args, input) {
  return new Promise((resolve, reject) => {
    const child = execFile('magick', args, { encoding: 'buffer', maxBuffer: 16 * 1024 * 1024, timeout: 15000 }, (err, stdout) => {
      if (err) reject(err);
      else resolve(stdout);
    });
    if (input) child.stdin.end(input);
  });
}

/** Extract the embedded camera JPEG from a Fujifilm .RAF (full preview if present, else EXIF thumb). */
export async function extractEmbeddedJpeg(file) {
  const h = await fs.promises.open(file);
  try {
    const head = Buffer.alloc(92);
    if ((await h.read(head, 0, 92, 0)).bytesRead === 92 && head.toString('latin1', 0, 15) === 'FUJIFILMCCD-RAW') {
      const off = head.readUInt32BE(84);
      const len = head.readUInt32BE(88);
      if (off >= 92 && len > 512 && len <= 24 * 1024 * 1024) {
        const b = Buffer.alloc(len);
        const { bytesRead } = await h.read(b, 0, len, off);
        if (bytesRead > 512 && b[0] === 0xff && b[1] === 0xd8) return b.subarray(0, bytesRead);
      }
    }
    return null;
  } finally {
    await h.close();
  }
}

/** Parse binary P6 PPM buffer -> { w, h, rgb: Uint8Array }. */
function parsePPM(buf) {
  let i = 0;
  const tokens = [];
  while (tokens.length < 4 && i < buf.length) {
    while (i < buf.length && (buf[i] === 32 || buf[i] === 9 || buf[i] === 10 || buf[i] === 13)) i++;
    if (buf[i] === 35) { while (i < buf.length && buf[i] !== 10) i++; continue; }
    let j = i;
    while (j < buf.length && buf[j] !== 32 && buf[j] !== 9 && buf[j] !== 10 && buf[j] !== 13) j++;
    tokens.push(buf.toString('latin1', i, j));
    i = j;
  }
  i += 1; // single whitespace byte after maxval
  const w = parseInt(tokens[1], 10), h = parseInt(tokens[2], 10);
  if (tokens[0] !== 'P6' || !w || !h || buf.length < i + w * h * 3) return null;
  return { w, h, rgb: buf.subarray(i, i + w * h * 3) };
}

const srgbToLin = new Float64Array(256);
for (let i = 0; i < 256; i++) {
  const x = i / 255;
  srgbToLin[i] = Math.max(1e-5, x <= 0.04045 ? x / 12.92 : Math.pow((x + 0.055) / 1.055, 2.4));
}
const linToSrgb = v => {
  const c = Math.max(0, Math.min(1, v));
  return c <= 0.0031308 ? 12.92 * c : 1.055 * Math.pow(c, 1 / 2.4) - 0.055;
};

/**
 * Clean-room Beer-Lambert rough positive inversion on an RGB8 preview image.
 * Uses a 16% inner border buffer + automatic rejection of opaque black negative holders and bare backlight
 * so even uncropped camera scans turn into clear, recognizable positive contact-sheet thumbnails.
 */
export function roughInvertRGB(w, h, rgb) {
  const hist = [new Int32Array(256), new Int32Array(256), new Int32Array(256)];
  const x0 = Math.floor(w * 0.16), x1 = Math.max(x0 + 1, Math.ceil(w * 0.84));
  const y0 = Math.floor(h * 0.16), y1 = Math.max(y0 + 1, Math.ceil(h * 0.84));

  // Pass 1: collect inner-frame histogram + log-chroma variance (distinguishes genuine B&W from unmasked colour like Phoenix 200)
  let valid = 0, sRG = 0, sGB = 0, sRG2 = 0, sGB2 = 0;
  for (let y = y0; y < y1; y++) {
    let o = (y * w + x0) * 3;
    for (let x = x0; x < x1; x++, o += 3) {
      const r = rgb[o], g = rgb[o + 1], b = rgb[o + 2];
      // Opaque black negative holder (very dark neutral) or clipped bare light table
      if ((r <= 18 && g <= 18 && b <= 18) || (r >= 252 && g >= 252 && b >= 252)) continue;
      hist[0][r]++; hist[1][g]++; hist[2][b]++;
      const lr = Math.log(Math.max(1, r)), lg = Math.log(Math.max(1, g)), lb = Math.log(Math.max(1, b));
      const rg = lr - lg, gb = lg - lb;
      sRG += rg; sGB += gb; sRG2 += rg * rg; sGB2 += gb * gb;
      valid++;
    }
  }
  // Fallback if frame was unusually dark/bright
  if (valid < Math.max(16, ((x1 - x0) * (y1 - y0)) * 0.12)) {
    hist[0].fill(0); hist[1].fill(0); hist[2].fill(0);
    valid = 0; sRG = 0; sGB = 0; sRG2 = 0; sGB2 = 0;
    for (let y = y0; y < y1; y++) {
      let o = (y * w + x0) * 3;
      for (let x = x0; x < x1; x++, o += 3) {
        const r = rgb[o], g = rgb[o + 1], b = rgb[o + 2];
        hist[0][r]++; hist[1][g]++; hist[2][b]++;
        const lr = Math.log(Math.max(1, r)), lg = Math.log(Math.max(1, g)), lb = Math.log(Math.max(1, b));
        const rg = lr - lg, gb = lg - lb;
        sRG += rg; sGB += gb; sRG2 += rg * rg; sGB2 += gb * gb;
        valid++;
      }
    }
  }

  // Compute per-channel optical density quantiles D = -log10(T)
  const qVal = (c, q) => {
    const target = q * valid;
    let cum = 0;
    for (let i = 0; i < 256; i++) {
      cum += hist[c][i];
      if (cum >= target) return -Math.log10(srgbToLin[i]);
    }
    return -Math.log10(srgbToLin[255]);
  };

  // On a negative: q=0.992 is high transmission (film base -> positive black),
  //                q=0.008 is low transmission (dense negative -> positive white).
  const dBlack = [0, 0, 0], dWhite = [0, 0, 0], dMid = [0, 0, 0];
  for (let c = 0; c < 3; c++) {
    dBlack[c] = qVal(c, 0.992);
    dWhite[c] = qVal(c, 0.008);
    dMid[c] = qVal(c, 0.50);
  }

  // Genuine B&W detection via pixel-level log-chroma standard deviation (unmasked colour films like Phoenix 200 have high chroma variance)
  const nSafe = Math.max(1, valid);
  const stdRG = Math.sqrt(Math.max(0, sRG2 / nSafe - (sRG / nSafe) ** 2));
  const stdGB = Math.sqrt(Math.max(0, sGB2 / nSafe - (sGB / nSafe) ** 2));
  const isBW = Math.hypot(stdRG, stdGB) < 0.075;
  if (isBW) {
    const bAvg = 0.25 * dBlack[0] + 0.60 * dBlack[1] + 0.15 * dBlack[2];
    const wAvg = 0.25 * dWhite[0] + 0.60 * dWhite[1] + 0.15 * dWhite[2];
    const mAvg = 0.25 * dMid[0] + 0.60 * dMid[1] + 0.15 * dMid[2];
    for (let c = 0; c < 3; c++) { dBlack[c] = bAvg; dWhite[c] = wAvg; dMid[c] = mAvg; }
  }

  // Midtone layer-gamma alignment (autoColor = 82%)
  const mNorm = [0, 0, 0];
  for (let c = 0; c < 3; c++) {
    mNorm[c] = Math.max(0.14, Math.min(0.86, (dMid[c] - dBlack[c]) / Math.max(0.08, dWhite[c] - dBlack[c])));
  }
  const mTargetBase = ((mNorm[0] + mNorm[1] + mNorm[2]) / 3) * 0.55 + 0.48 * 0.45;
  const gamma = [1, 1, 1];
  for (let c = 0; c < 3; c++) {
    const t = mNorm[c] + 0.82 * (mTargetBase - mNorm[c]);
    gamma[c] = Math.max(0.55, Math.min(1.75, Math.log(Math.max(0.12, Math.min(0.88, t))) / Math.log(mNorm[c])));
  }

  // Precompute 256-entry LUT per channel (RA-4 print response + gentle S-curve)
  const paperK = 1.28, denom = Math.pow(10, paperK) - 1;
  const lut = [new Uint8Array(256), new Uint8Array(256), new Uint8Array(256)];
  for (let c = 0; c < 3; c++) {
    const dB = dBlack[c], span = Math.max(0.08, dWhite[c] - dB), g = gamma[c];
    for (let xi = 0; xi < 256; xi++) {
      const D = -Math.log10(srgbToLin[xi]);
      let u = (D - dB) / span;
      if (u > 1) { const ex = u - 1; u = 1 + 0.08 * ex / (ex + 0.08); }
      else if (u < 0) { const ex = -u; u = -0.06 * ex / (ex + 0.06); }
      const uAdj = Math.pow(Math.max(0, Math.min(1, u)), g);
      const lin = (Math.pow(10, paperK * Math.min(1.1, uAdj)) - 1) / denom;
      let y = linToSrgb(lin);
      // Gentle RA-4 S-curve
      y = Math.max(0, Math.min(1, y - 0.10 * Math.sin(2 * Math.PI * y) / (2 * Math.PI)));
      lut[c][xi] = Math.round(y * 255);
    }
  }

  // Apply LUT + slight contact-sheet saturation boost (+10% for colour negatives)
  const out = Buffer.allocUnsafe(w * h * 3);
  const sat = isBW ? 0 : 1.10;
  for (let i = 0, n = w * h * 3; i < n; i += 3) {
    let r = lut[0][rgb[i]], g = lut[1][rgb[i + 1]], b = lut[2][rgb[i + 2]];
    if (sat !== 1) {
      const y = 0.299 * r + 0.587 * g + 0.114 * b;
      r = Math.max(0, Math.min(255, Math.round(y + sat * (r - y))));
      g = Math.max(0, Math.min(255, Math.round(y + sat * (g - y))));
      b = Math.max(0, Math.min(255, Math.round(y + sat * (b - y))));
    }
    out[i] = r; out[i + 1] = g; out[i + 2] = b;
  }
  return out;
}

/** The camera's own picture of a RAW file, 480 px, the way the sensor saw it: { w, h, rgb } */
export async function embeddedPicture(rawFile) {
  const jpeg = await extractEmbeddedJpeg(rawFile);
  if (!jpeg) return null;
  return parsePPM(await runMagick(['-define', 'jpeg:size=1000x1000', 'jpeg:-', '-thumbnail', '480x480>', '-colorspace', 'sRGB', '-depth', '8', 'ppm:-'], jpeg));
}

export const autoThumb = (dir, name) => path.join(dir, name + '.auto2.jpg');
export const userThumb = (dir, name) => path.join(dir, name + '.user.jpg');
export async function saveJpeg({ w, h, rgb }, dir, name) {
  const jpg = await runMagick(['ppm:-', '-strip', '-sampling-factor', '4:2:0', '-quality', '78', 'jpeg:-'], Buffer.concat([Buffer.from(`P6\n${w} ${h}\n255\n`, 'latin1'), rgb]));
  if (!jpg || jpg.length < 200) return null;
  await fs.promises.mkdir(dir, { recursive: true });
  const to = autoThumb(dir, name), tmp = to + '.' + process.pid + Math.random().toString(36).slice(2) + '.tmp';
  await fs.promises.writeFile(tmp, jpg);
  await fs.promises.rename(tmp, to);
  await fs.promises.rm(path.join(dir, name + '.auto.jpg'), { force: true }); // the smaller one of an earlier version
  return jpg;
}

/** The automatic positive of a RAW file, from the cache or made now. positive: the native version, when this machine has it */
export async function positivePreview(rawFile, cacheDir, name, positive) {
  const st = await fs.promises.stat(rawFile).catch(() => null);
  if (!st?.isFile()) return null;
  const at = autoThumb(cacheDir, name), have = await fs.promises.stat(at).catch(() => null);
  if (have && have.mtimeMs >= st.mtimeMs && have.size > 200) return fs.promises.readFile(at);
  try {
    let p = await positive?.(rawFile).catch(() => null);
    if (!p) { p = await embeddedPicture(rawFile); if (p) p.rgb = roughInvertRGB(p.w, p.h, p.rgb); }
    return p ? await saveJpeg(p, cacheDir, name) : null;
  } catch {
    return null;
  }
}
