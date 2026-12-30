#!/usr/bin/env python3
"""What the raw files of a roll say about the scanning, the film and each photo. Our own measurements, no guesses by an AI.

Reads every raw file once (about a second each, kept in report-cache.json) and never writes to it.

  roll_report.py <roll folder>      writes <roll folder>/report.json

How each thing is measured
  focus     Film grain covers the whole frame, so it shows whether the scan is sharp, also where the picture is not. In even places the
            grain's fine part (neighbouring blocks of 3 pixels) is compared with its coarse part (4 blocks apart). Sensor noise is taken off first.
            A scan is judged against the rest of its own roll, because every film has other grain. Nine places show a tilted or curled film.
  detail    The same comparison along the strongest edges of the picture: a sharp edge changes at once, a blurred one gradually.
  exposure  Densities over the clear film edge. Thin: hardly anything darker than clear film. Dense: the bright parts are near the end of the film.
  light     How far the clear film is from the sensor's limit, and how even it is on the four sides.
  twins     The same negative scanned more than once: the density patterns match, also upside down or a little shifted.
"""
import json, multiprocessing as mp, os, struct, sys, time
from pathlib import Path
import numpy as np

VERSION = 2
KINDS = ('.raf', '.dng', '.arw', '.nef', '.cr2', '.cr3', '.orf', '.rw2')
GW, GH = 36, 26                 # the density grid of film.h
ELECTRONS = 3.2                 # light particles per step of the X-T4's sensor at ISO 160: from the noise of even places
BASE_ISO = 160


def scan_record(path):
    """what film_cli measured (NFScan in film.h): clear film edge, picture inside the edges, densities on a grid"""
    try: b = Path(path).read_bytes()
    except OSError: return None
    if len(b) != 28 * 4 + GW * GH * 12: return None
    f = np.frombuffer(b, '<f4'); i = np.frombuffer(b, '<i4')
    return {'rim': f[0:3], 'rect': f[3:7], 'sides': int(i[7]), 'side': f[8:20].reshape(4, 3), 'has': i[20:24] != 0, 'grid': f[28:].reshape(GH, GW, 3)}


def shot(path):
    """ISO and shutter time, from the picture inside the raw file"""
    try:
        import io
        from PIL import Image
        with open(path, 'rb') as f:
            head = f.read(120)
            if head[:8] != b'FUJIFILM': return {}
            at, n = struct.unpack('>II', head[84:92]); f.seek(at)
            e = Image.open(io.BytesIO(f.read(min(n, 400000)))).getexif().get_ifd(0x8769)
        return {'iso': int(e.get(34855) or 0), 'time': float(e.get(33434) or 0)}
    except Exception: return {}


def green_blocks(raw, colours, black):
    """mean of every 2x2 block of green pixels. X-Trans has one every 3 pixels; other sensors: every 2x2 pixels, their greens"""
    c = colours[:6, :6]
    if c.shape == (6, 6):
        at = [(y, x) for y in range(3) for x in range(3) if all(c[(y + j + a) % 6, (x + i + b) % 6] == 1 for j in (0, 1) for i in (0, 1) for a in (0, 3) for b in (0, 3))]
        if at:
            y, x = at[0]; h, w = (raw.shape[0] - y - 1) // 3, (raw.shape[1] - x - 1) // 3
            p = lambda j, i: raw[y + j::3, x + i::3][:h, :w].astype(np.float32)
            return (p(0, 0) + p(0, 1) + p(1, 0) + p(1, 1)) / 4 - black, 3, 4
    h, w = raw.shape[0] // 2, raw.shape[1] // 2
    g = [raw[j::2, i::2][:h, :w].astype(np.float32) for j in (0, 1) for i in (0, 1) if colours[j, i] == 1]
    return sum(g) / len(g) - black, 2, len(g)


T = 32                          # a place that is judged on its own: 32 x 32 blocks, 96 pixels of the X-T4


def lag(L, dy, dx):
    """per place: half the mean squared difference between blocks dy, dx apart"""
    h, w = L.shape[0] // T * T, L.shape[1] // T * T
    y1, x0, x1 = h - dy, max(0, -dx), w - max(dx, 0)
    d, n = np.zeros((h, w), np.float32), np.zeros((h, w), np.float32)
    d[:y1, x0:x1] = (L[dy:h, x0 + dx:x1 + dx] - L[:y1, x0:x1]) ** 2; n[:y1, x0:x1] = 1
    s = lambda v: v.reshape(h // T, T, w // T, T).sum((1, 3))
    return s(d) / s(n) / 2


def grain(M, noise_n, white, base, iso):
    """fine and coarse grain in each tile, without the sensor's own noise"""
    h, w = M.shape[0] // T * T, M.shape[1] // T * T
    level = M[:h, :w].reshape(h // T, T, w // T, T).mean((1, 3))
    L = np.log(np.maximum(M, 1))
    noise = 1 / (ELECTRONS * BASE_ISO / max(iso or BASE_ISO, BASE_ISO) * noise_n * np.maximum(level, 1))
    # across, down and both diagonals: a scan that moved keeps its fine grain in one direction only
    fine = [lag(L, *v) - noise for v in ((0, 1), (1, 0), (1, 1), (1, -1))]
    return {'d': np.log10(base * white / np.maximum(level, 1)), 'fine': fine, 'coarse': (lag(L, 0, 4) + lag(L, 4, 0)) / 2 - noise}


def detail(M, inside):
    """how sudden the strongest edges are: .5 and up sharp, near .06 a slow ramp. Blocks are averaged 2x2 first, against grain"""
    h, w = M.shape[0] // 2 * 2, M.shape[1] // 2 * 2
    L = np.log(np.maximum(M[:h, :w].reshape(h // 2, 2, w // 2, 2).mean((1, 3)), 1))
    near, far = (lag(L, 0, 1), lag(L, 1, 0)), (lag(L, 0, 4), lag(L, 4, 0))   # 6 and 24 pixels on the X-T4
    small = inside.repeat(1, 0)[::2, ::2]
    out = []
    for n, f in zip(near, far):
        s = small[:n.shape[0], :n.shape[1]]; n, f = n[:s.shape[0], :s.shape[1]], f[:s.shape[0], :s.shape[1]]
        v = np.where(s, f, 0); quiet = np.median(f[s]) if s.any() else 0
        z = v >= max(np.quantile(v, .97), 1e-9)
        if z.sum() >= 4: out.append((float(np.median(n[z] / f[z])), float(np.median(f[z]) / max(quiet, 1e-9))))
    return out


def photo(job):
    """everything that needs the full raw file"""
    import rawpy
    path, scan = job
    try:
        with rawpy.imread(path) as r:
            raw = np.ascontiguousarray(r.raw_image_visible); c = np.array(r.raw_colors_visible[:6, :6]); c[c == 3] = 1
            black, white = float(np.mean(r.black_level_per_channel)), float(r.white_level)
        return examine(raw, c, black, white, scan_record(scan), shot(path))
    except Exception as err:
        return {'error': f'{Path(path).name}: {err}'}


def examine(raw, c, black, white, s, e):
    span = white - black
    M, _, n = green_blocks(raw, c, black)
    rect = s['rect'] if s else (0.03, 0.04, .97, .96)
    base = float(s['rim'][1]) if s and s['sides'] else float(np.quantile(M[::8, ::8], .995)) / span
    g = grain(M, n, span, base, e.get('iso'))
    th, tw = g['d'].shape
    yy, xx = np.mgrid[0:th, 0:tw]; yy, xx = (yy + .5) * T / M.shape[0], (xx + .5) * T / M.shape[1]
    inside = (xx > rect[0] + .015) & (xx < rect[2] - .015) & (yy > rect[1] + .015) & (yy < rect[3] - .015)
    third = lambda v, a, b: np.clip(((v - a) / (b - a) * 3).astype(int), 0, 2)
    zone = third(yy, rect[1], rect[3]) * 3 + third(xx, rect[0], rect[2])
    # places that may be nothing but grain; which ones are is decided when the whole roll is known
    z = inside & (g['d'] > .12) & (g['d'] < 1.3) & (g['coarse'] > 0)
    t = np.stack([zone[z], g['d'][z], g['coarse'][z] * 1e4, *(f[z] * 1e4 for f in g['fine'])], 1)
    t = t[np.argsort(t[:, 2])[:max(40, len(t) // 2)]].astype(np.float16)
    out = {'tiles': t, 'detail': detail(M, inside), 'clip': round(float(np.mean(raw[::7, ::5] >= white - 2)) * 100, 2), **e}
    return out


# ---- what it means, once the whole roll is known ----
BANDS = (.3, .5, .7, .9, 1.1)   # densities over clear film; grain differs between them
FEW = 40                        # places needed before anything is said about focus
SIDES = ('top', 'bottom', 'left', 'right')


def grain_of(photos):
    """the grain of this film: coarse part, and fine part of its sharp scans, for each density"""
    rough, sharp = np.full((len(photos), 6), np.nan), np.full((len(photos), 6), np.nan)
    band = [np.digitize(p['tiles'][:, 1], BANDS) for p in photos]
    for i, p in enumerate(photos):
        for b in range(6):
            z = band[i] == b
            if z.sum() >= 8: rough[i, b] = np.quantile(p['tiles'][z, 2], .2)
    enough = lambda v, q: np.array([np.nanquantile(c, q) if np.isfinite(c).sum() >= min(3, len(photos)) else np.nan for c in v.T])
    coarse = enough(rough, .5)
    for i, p in enumerate(photos):
        t = p['tiles']; r = coarse[band[i]]; z = (t[:, 2] < 1.7 * r) & (t[:, 2] > .3 * r)
        for b in range(6):
            q = z & (band[i] == b)
            if q.sum() >= 8: sharp[i, b] = np.median(t[q, 3:5].mean(1))
    return coarse, enough(sharp, .7)


def focus_of(p, coarse, sharp):
    """how much of the film's fine grain is in this scan (1: as in the sharp scans of its roll), per direction and per place"""
    t = p['tiles']; b = np.digitize(t[:, 1], BANDS); r, f = coarse[b], sharp[b]
    z = np.isfinite(f) & (t[:, 1] > .22) & (t[:, 2] < 1.7 * r)   # nearly clear film has little grain of its own. No lower limit: a badly blurred scan has lost the coarse grain as well
    if z.sum() < FEW: return {'places': int(z.sum())}
    part = t[z, 3:] / f[z, None]; whole = part[:, :2].mean(1); m = np.median(part, 0).clip(1e-3)
    zones = [float(np.median(whole[t[z, 0] == k])) if (t[z, 0] == k).sum() >= 8 else None for k in range(9)]
    return {'places': int(z.sum()), 'focus': float(np.median(whole)), 'top': float(np.quantile(whole, .8)), 'way': (float((m[1] - m[0]) / (m[1] + m[0])), float((m[3] - m[2]) / (m[3] + m[2]))), 'zones': zones}


def lean(zones, usual):
    """the side that is out of focus while the opposite one is sharp: film that is tilted or curled. None: flat, or not known"""
    g = np.array([np.nan if v is None else v for v in zones]).reshape(3, 3) / usual
    best = None
    for name, bad, good in (('top', g[0], g[2]), ('bottom', g[2], g[0]), ('left', g[:, 0], g[:, 2]), ('right', g[:, 2], g[:, 0])):
        if np.isfinite(bad).sum() < 2 or np.isfinite(good).sum() < 2: continue
        a, b = np.nanmax(bad), np.nanmedian(good)
        if b > .7 and a < .55 * b and (best is None or a / b < best[1]): best = (name, float(a / b))
    return best


def twins(names, scans):
    """groups of scans of the same negative"""
    idx = [i for i, n in enumerate(names) if scans.get(n)]
    if len(idx) < 2: return []
    G = np.stack([scans[names[i]]['grid'][:, :, 1] for i in idx]); G = np.where(np.isfinite(G), G, 0)
    def flat(g): g = g - g.mean((1, 2), keepdims=True); return (g / np.sqrt((g ** 2).sum((1, 2), keepdims=True) + 1e-6)).reshape(len(g), -1)
    A, best = flat(G[:, 2:-2, 2:-2]), np.zeros((len(idx), len(idx)))
    for H in (G, G[:, ::-1, ::-1]):
        for dy in range(5):
            for dx in range(5): best = np.maximum(best, A @ flat(H[:, dy:GH - 4 + dy, dx:GW - 4 + dx]).T)
    even = G[:, 2:-2, 2:-2].std((1, 2)) < .03            # blank frames all look alike
    of = list(range(len(idx)))
    for i, j in zip(*np.where(np.triu(best, 1) > .99)):
        if idx[j] - idx[i] <= 12 and not even[i] and not even[j]:
            a, b = of[i], of[j]; of = [a if q == b else q for q in of]
    groups = {}
    for i, k in enumerate(of): groups.setdefault(k, []).append(names[idx[i]])
    return [g for g in groups.values() if len(g) > 1]


def decide(names, photos, scans, films, prints):
    """photos: what photo() measured; films: roll number of each; prints: the automatic print, which knows the roll's clear film"""
    good = [n for n in names if 'tiles' in photos.get(n, {})]
    rolls = {}
    for n in good: rolls.setdefault(films.get(n, 0), []).append(n)
    out, cards = {n: {} for n in good}, []
    for k, l in rolls.items():
        coarse, sharp = grain_of([photos[n] for n in l])
        for n in l: out[n].update(focus_of(photos[n], coarse, sharp))
        mid = coarse[1:4]; rims = []
        for n in l:
            s, p = scans.get(n), prints.get(n)
            rim = np.array(p[1:4]) if p else s['rim'] if s and s['sides'] else None
            if rim is None or not (rim > 0).all(): continue
            rims.append(rim)
            if s:
                d = (s['grid'][2:-2, 2:-2, 1] + np.log10(rim[1])).ravel(); q = np.quantile(d[np.isfinite(d)], (.1, .5, .9, .98, 1)); out[n]['density'] = [round(float(v), 3) for v in q]
        clean = [r for n, r in zip(l, rims) if photos[n]['clip'] < .5] or rims
        cards.append({'film': int(k), 'photos': l, 'grain': float(np.sqrt(np.nanmean(mid) * 1e-4)) if np.isfinite(mid).any() else None,
                      'base': [float(v) for v in np.median(rims, 0)] if rims else None, 'peak': float(np.quantile(np.max(clean, 1), .9)) if clean else None})
        w = np.array([out[n]['way'] for n in l if 'way' in out[n]])
        usual = np.median(w, 0) if len(w) >= 5 else np.zeros(2)          # what the lens and the sensor do to every scan
        for n in l:
            o = out[n]
            if 'way' not in o: continue
            v = np.array(o['way']) - usual; o['moved'] = float(np.hypot(*v)); o['angle'] = float(np.degrees(.5 * np.arctan2(v[1], v[0]))) % 180
    z = np.array([[np.nan if v is None else v for v in o['zones']] for o in out.values() if 'zones' in o], float).reshape(-1, 3, 3)
    shape = np.ones((3, 3))
    if len(z) >= 12:
        import warnings
        with warnings.catch_warnings(): warnings.simplefilter('ignore'); shape = np.nanmedian(z, 0)
        shape = np.where(np.isfinite(shape), shape / np.nanmax(shape), 1)
    for o in out.values():
        if 'zones' in o: o['lean'] = lean(o['zones'], shape)
    return out, cards


# ---- kept between runs, so only new photos are read again ----
def recall(file):
    try:
        import io
        with np.load(io.BytesIO(file.read_bytes()), allow_pickle=False) as z:
            meta = json.loads(str(z['meta']))
            if meta['version'] not in (1, 2): return {}      # both measured the same way
            tiles, at, out = z['tiles'], 0, {}
            for n, p in meta['photos'].items():
                k = p.pop('n'); p['tiles'] = tiles[at:at + k].astype(np.float32); at += k; out[n] = p
            return out
    except Exception: return {}         # nothing there, or damaged: measure again


def keep(file, photos):
    ok = {n: p for n, p in photos.items() if 'tiles' in p}
    meta = {'version': VERSION, 'photos': {n: {**{k: v for k, v in p.items() if k != 'tiles'}, 'n': len(p['tiles'])} for n, p in ok.items()}}
    tmp = file.with_name('.' + file.name + '.tmp.npz')
    np.savez_compressed(tmp, meta=json.dumps(meta), tiles=np.concatenate([p['tiles'] for p in ok.values()]).astype(np.float16) if ok else np.zeros((0, 7), np.float16))
    tmp.replace(file)


def measure(folder, workers=2):
    names = sorted(p.name for p in (folder / 'raw').iterdir() if p.suffix.lower() in KINDS and not p.name.startswith('.'))
    cache = folder / 'report-cache.npz'; had = recall(cache); photos, todo = {}, []
    for n in names:
        st = (folder / 'raw' / n).stat(); sig = [st.st_size, int(st.st_mtime), int((folder / 'film' / (n + '.scan')).exists())]
        if had.get(n, {}).get('sig') == sig: photos[n] = had[n]
        else: todo.append((n, sig))
    if todo:
        os.environ.update(OMP_NUM_THREADS='1', OPENBLAS_NUM_THREADS='1')
        jobs = [(str(folder / 'raw' / n), str(folder / 'film' / (n + '.scan'))) for n, _ in todo]
        with mp.get_context('spawn').Pool(min(workers, len(jobs)), initializer=os.nice, initargs=(10,)) as pool:
            for i, ((n, sig), p) in enumerate(zip(todo, pool.imap(photo, jobs))):
                photos[n] = {**p, 'sig': sig}
                if (i + 1) % 10 == 0 or i + 1 == len(todo): print(f'progress {i + 1} {len(todo)}', flush=True)
                if (i + 1) % 60 == 0: keep(cache, photos)      # a restart does not lose everything
        keep(cache, photos)
        photos.update({n: p for n, p in recall(cache).items() if n in photos})   # the same numbers as next time
    return names, photos


short = lambda n: n.rsplit('.', 1)[0]
def listed(l, most=6): return ', '.join(map(short, l[:most])) + (f' and {len(l) - most} more' if len(l) > most else '')
def count(n, one, many=None): return f'{n} {one if n == 1 else many or one + "s"}'


def findings(names, photos, scans, out, cards):
    """what to do about it, the most useful first. Every item: kind, title, text, photos"""
    todo, setup, bad = [], [], set()
    def add(where, kind, title, text, l=()): where.append({'kind': kind, 'title': title, 'text': text, 'photos': list(l)})
    lost = [n for n in names if photos.get(n, {}).get('clip', 0) > .5]
    sure = lambda n, k: 'focus' in out.get(n, {}) and out[n]['places'] >= k and n not in lost
    moved = [n for n in names if sure(n, 200) and out[n]['moved'] > .14 and out[n]['focus'] < .65]
    leaning = [n for n in names if n not in moved and sure(n, 200) and out[n]['lean']]
    soft = [n for n in names if n not in moved and n not in leaning and sure(n, 200) and out[n]['focus'] < .5 and out[n]['top'] < .72]   # sharp anywhere: then it is the subject
    same = twins(names, scans)
    def value(n):                                       # a scan with burnt-out clear film is worth less than a slightly softer one
        o = out.get(n, {}); return (n not in lost, n not in moved, round(o.get('focus', 0) / .06), -names.index(n))
    groups = []
    for g in same:
        best = max(g, key=value); f = [out[n].get('focus') for n in g if n in out]
        poor = lambda n: n in moved + soft + leaning + lost
        worse = [n for n in g if n != best and out.get(n, {}).get('focus') is not None and out[best].get('focus') is not None and (poor(n) or out[n]['focus'] < .8 * out[best]['focus'])] if best in out and not poor(best) else []
        groups.append({'photos': g, 'best': best, 'worse': worse})
    spare = {n: g['best'] for g in groups for n in g['worse']}
    def rescan(l): return [n for n in l if n not in spare]
    def but(l): return ''.join(f' {short(n)} already has a better scan: {short(spare[n])}.' for n in l if n in spare)
    if moved: add(todo, 'moved', 'The camera or film moved during the scan', 'The film grain is smeared in one direction.' + (' Scan again with a self-timer or remote, and let the film settle first.' if rescan(moved) else '') + but(moved), moved)
    if soft: add(todo, 'soft', 'Scan is out of focus', 'The film grain is much softer than on the rest of the roll.' + (' Focus on the grain at full magnification and scan again.' if rescan(soft) else '') + but(soft), soft)
    if leaning: add(todo, 'lean', 'Film was not flat', 'One side is sharp and the other is not: ' + ', '.join(f'{short(n)} ({out[n]["lean"][0]} side)' for n in leaning[:6]) + '. Flatten the film in the holder and scan again.', leaning)
    if lost: add(todo, 'clipped', 'Scan is overexposed', 'The brightest parts of the negative, the shadows of the photo, are lost in the scan. Scan again with less light.' + but(lost), lost)
    pick = [g for g in groups if g['worse']]
    if pick: add(todo, 'better', 'Scanned more than once: use the best one', ' '.join(f'{short(g["best"])} is better than {" and ".join(map(short, g["worse"]))}.' for g in pick[:8]), [g['best'] for g in pick])
    equal = [g for g in groups if not g['worse']]
    if equal: add(todo, 'twins', 'Same negative scanned more than once', 'No clear winner, so you can keep either one: ' + ', '.join(' = '.join(short(n) for n in g['photos']) for g in equal[:14]) + (f' and {len(equal) - 14} more' if len(equal) > 14 else '') + '.', [n for g in equal for n in g['photos']])
    blank = [n for n in names if n not in lost and out.get(n, {}).get('density') and out[n]['density'][4] < .12]
    dim = [n for n in names if n not in lost and n not in blank and out.get(n, {}).get('density') and out[n]['density'][2] < .15]
    if blank: add(todo, 'blank', 'Almost nothing on the film', 'Hardly any density above clear film: a blank frame, or a night photo with far too little light.', blank)
    if dim: add(todo, 'thin', 'Very thin negative', 'Little light reached most of the film: a night photo, or underexposed. Expect grain and few details in the dark parts. A new scan does not bring them back.', dim)

    # the scanning set-up: only what shows in the whole album
    z = np.array([[np.nan if v is None else v for v in out[n]['zones']] for n in names if 'zones' in out.get(n, {}) and n not in moved + soft + leaning], float).reshape(-1, 3, 3)
    if len(z) >= 12:
        col, row = [np.nanmedian(z[:, :, i]) for i in (0, 1, 2)], [np.nanmedian(z[:, i]) for i in (0, 1, 2)]
        weak = [(a if v[0] < v[2] else b, b if v[0] < v[2] else a, min(v[0], v[2]) / max(v[0], v[2])) for v, a, b in ((col, 'left', 'right'), (row, 'top', 'bottom')) if min(v[0], v[2]) < .87 * max(v[0], v[2])]
        if weak:
            sides = ' and the '.join(w[0] for w in weak)
            add(setup, 'parallel', f'The {sides} of the camera picture is softer in most scans' if len(weak) == 1 else f'The {sides} of the camera picture are softer in most scans',
                ' '.join(f'The {w[0]} keeps about {round(100 * w[2])}% of the fine grain that the {w[1]} has.' for w in weak) + ' Either the camera and the film are not parallel, or the lens is a little off centre. Put a small mirror where the film goes: the lens should be in the middle of its own reflection. If it stays soft on the same side after that, it is the lens.')
        corner = np.nanmedian(z[:, ::2, ::2]) / max(np.nanmedian(z[:, 1, 1]), 1e-6)
        if corner < .75 and not setup: add(setup, 'corners', 'Corners are softer than the middle', f'They keep about {round(100 * corner)}% of the fine grain in the middle. Try closing the scanning lens one stop.')
    even = []
    for a, b in ((0, 1), (2, 3)):
        v = [np.log2(s['side'][a, 1] / s['side'][b, 1]) for s in map(scans.get, names) if s and s['has'][a] and s['has'][b] and (s['side'][[a, b], 1] > 0).all()]
        if len(v) >= 12 and abs(np.median(v)) >= .15: even.append(f'the {SIDES[b if np.median(v) > 0 else a]} edge gets {round(100 * (1 - 2 ** -abs(np.median(v))))}% less than the {SIDES[a if np.median(v) > 0 else b]}')
    if even: add(setup, 'uneven', 'The scanning light is uneven', 'Measured on the clear film edge: ' + ' and '.join(even) + '. Centre the film over the light.')
    iso = [photos[n]['iso'] for n in names if photos.get(n, {}).get('iso')]
    high = [v for v in iso if v > 1.5 * BASE_ISO]
    if iso and len(high) > .2 * len(iso): add(setup, 'iso', 'Scan at a lower ISO', f'{len(high)} of {len(iso)} scans used ISO {max(set(high), key=high.count)}. Use ISO {BASE_ISO} and a longer shutter time: that is less noise on top of the grain.')
    return todo, setup, groups


def evenness(names, out):
    """how sharp each ninth of the camera picture usually is, against the sharpest one"""
    z = [out[n]['zones'] for n in names if 'zones' in out.get(n, {})]
    if len(z) < 12: return None
    z = np.array([[np.nan if v is None else v for v in l] for l in z], float); z = z[:, ~np.isnan(z).all(0)] if np.isnan(z).all(0).any() else z
    if z.shape[1] != 9: return None
    m = np.nanmedian(z, 0); return [round(float(v / m.max()), 2) for v in m] if m.max() > 0 else None


def advice(peak):
    if not peak: return None
    room = -np.log2(peak) - .33                          # a third of a stop is kept free
    return 0. if abs(room) < .5 and room > 0 else round(float(room), 1)


def report(names, photos, scans, films, prints):
    out, cards = decide(names, photos, scans, films, prints)
    todo, setup, groups = findings(names, photos, scans, out, cards)
    grain = [c['grain'] for c in cards if c['grain'] and len(c['photos']) >= 8]
    usual = float(np.median(grain)) if len(grain) >= 3 else None
    rolls = []
    for i, c in enumerate(cards):
        l = c['photos']; f = [out[n]['focus'] for n in l if 'focus' in out[n]]; d = [out[n]['density'][1] for n in l if 'density' in out[n] and photos[n]['clip'] < .5]
        rolls.append({'n': i + 1, 'film': c['film'], 'first': l[0], 'last': l[-1], 'photos': len(l), 'light': advice(c['peak']), 'grain': round(c['grain'] / usual, 2) if usual and c['grain'] and len(l) >= 8 else None,
                      'sharp': round(float(np.mean([v >= .65 for v in f])), 2) if f else None, 'density': round(float(np.median(d)), 2) if d else None, 'base': [round(v, 4) for v in c['base']] if c['base'] else None})
    failed = [n for n in names if n not in out]
    low = [r for r in rolls if (r['light'] or 0) >= .5]
    if low: setup.insert(0, {'kind': 'light', 'title': 'Use more scanning light', 'photos': [], 'text': ' '.join(f'Roll {r["n"]}: {r["light"]:.1f} stops.' for r in low) + ' More light means less sensor noise in the bright parts of the photo. Lengthen the shutter time, keep the aperture.'})
    if failed: todo.append({'kind': 'unread', 'title': 'Could not be read', 'text': 'The file may be damaged. Copy it from the memory card again.', 'photos': failed})
    each = {n: {k: v for k, v in (('focus', round(o['focus'], 2) if 'focus' in o else None), ('zones', [None if v is None else round(v, 2) for v in o['zones']] if 'zones' in o else None), ('density', o.get('density')), ('clip', photos[n]['clip'])) if v is not None} for n, o in out.items()}
    head = f'{count(len(out), "scan")} measured, {count(len(rolls), "roll")}. ' + (f'{len({n for t in todo if t["kind"] in ("moved", "soft", "lean", "clipped") for n in t["photos"]})} worth scanning again.' if any(t['kind'] in ('moved', 'soft', 'lean', 'clipped') for t in todo) else 'No scan needs doing again.')
    if out and not any('focus' in o for o in out.values()): head = f'{count(len(out), "scan")} read. The film in them is not measured yet, so focus and exposure are missing.'
    lines = [head] + [f'{t["title"]}{": " + listed(t["photos"]) if t["photos"] and t["kind"] not in ("twins", "better", "lean") else ""}. {t["text"]}' for t in todo + setup]
    lines.append('\n'.join(f'Roll {r["n"]}: {short(r["first"])} to {short(r["last"])}, {count(r["photos"], "photo")}' + (f', {round(100 * r["sharp"])}% sharp scans' if r['sharp'] is not None else '') + (f', grain {abs(round(100 * r["grain"] - 100))}% {"coarser" if r["grain"] > 1 else "finer"} than usual here' if r['grain'] and abs(r['grain'] - 1) >= .03 else '') + '.' for r in rolls))
    marks = {}
    for x in todo:
        for n in x['photos']: marks.setdefault(n, []).append(x['kind'])
    for n, k in marks.items():
        if n in each: each[n]['marks'] = k
    return {'version': VERSION, 'updatedAt': int(time.time() * 1000), 'headline': head, 'todo': todo, 'setup': setup, 'map': evenness(names, out), 'rolls': rolls, 'photos': each, 'summary': '\n\n'.join(lines)}


def main(folder):
    names, photos = measure(folder)
    if not names: raise SystemExit('No raw files in this roll')
    try: seen = json.loads((folder / 'orient.json').read_text()).get('photos', {})
    except (OSError, ValueError): seen = {}
    scans = {n: scan_record(folder / 'film' / (n + '.scan')) for n in names}
    films = {n: seen.get(n, {}).get('film', 0) for n in names}
    prints = {n: v for n in names if len(v := [float(x) for x in (seen.get(n, {}).get('auto4') or '').split()]) >= 12}
    r = report(names, photos, scans, films, prints)
    tmp = folder / '.report.json.tmp'; tmp.write_text(json.dumps(r, separators=(',', ':'), allow_nan=False)); tmp.replace(folder / 'report.json')
    print(r['headline'])


if __name__ == '__main__':
    if len(sys.argv) != 2: raise SystemExit(__doc__)
    main(Path(sys.argv[1]).resolve())
