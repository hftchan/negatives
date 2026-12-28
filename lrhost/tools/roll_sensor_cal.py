#!/usr/bin/env python3
"""Dust on the sensor and faulty pixels, measured from the scans themselves.

A scan of film shows another picture each time, but dust on the sensor stays where it is. The median over many
frames of how much darker a place is than its surroundings makes the pictures cancel out and leaves the dust.
Frames are taken in groups of up to 48 in a row, because dust comes and goes. A spot counts when at least two
groups agree on it, also groups of other rolls from the same camera; edges of the film holder fail that test
or the test that a spot stands alone. Reads the raw files, never writes to them.

  roll_sensor_cal.py <roll folder>      writes <roll folder>/sensorcal.json
"""
import ctypes as ct, json, multiprocessing as mp, os, subprocess, sys, time
from pathlib import Path
import numpy as np

C = Path(__file__).resolve().parents[1] / 'native' / 'c'
WORK = Path.home() / '.cache' / 'lrhost'
KINDS = ('.raf', '.dng', '.arw', '.nef', '.cr2', '.cr3', '.orf', '.rw2')
GROUP, MIN, EDGE = 48, 12, 30   # frames in a group, fewest that say anything, blocks left out at the rim


class Sensor(ct.Structure):
    _fields_ = [('raw', ct.c_void_p), ('base', ct.c_void_p), ('base_bytes', ct.c_size_t), ('base_offset', ct.c_size_t),
                ('pitch', ct.c_int), ('w', ct.c_int), ('h', ct.c_int), ('period', ct.c_int), ('cfa', ct.c_ubyte * 36),
                ('black', ct.c_uint * 36), ('white', ct.c_uint), ('mul', ct.c_float * 3), ('scale', ct.c_float * 3),
                ('cam', ct.c_float * 9), ('crop', ct.c_int * 4)]


def library():
    src = [C / n for n in ('xfilm.c', 'xtrans.c', 'render.c', 'optics.c')]
    so = WORK / 'libsensor.so'
    newest = max(p.stat().st_mtime for p in src + [C / 'optics.h', C / 'native.h'])
    if not so.exists() or so.stat().st_mtime < newest:
        WORK.mkdir(parents=True, exist_ok=True)
        tmp = so.with_name(f'libsensor.{os.getpid()}.so')
        subprocess.run(['cc', '-O2', '-shared', '-fPIC', '-std=gnu11', f'-I{C}', *map(str, src), '-lm', '-lpthread', '-o', str(tmp)], check=True)
        tmp.replace(so)
    lib = ct.CDLL(str(so))
    lib.nr_hot.argtypes = [ct.POINTER(Sensor), ct.POINTER(ct.c_int), ct.POINTER(ct.c_uint16), ct.c_int]
    return lib


def frame(path):
    """One raw file: log of the mean green of every 6x6 pixels, its faulty pixels, and how it was exposed."""
    import rawpy
    try:
        with rawpy.imread(path) as r:
            raw = np.ascontiguousarray(r.raw_image_visible)
            h, w = raw.shape
            cfa = np.array(r.raw_colors_visible[:6, :6]); cfa[cfa == 3] = 1
            black, white = float(np.mean(r.black_level_per_channel)), int(r.white_level)
            six = r.raw_pattern is None or r.raw_pattern.shape == (6, 6)
    except Exception as e:
        return {'error': f'{Path(path).name}: {e}'}
    mh, mw = h // 6, w // 6
    g, n = np.zeros((mh, mw), np.float32), 0
    for y in range(6):
        for x in range(6):
            if cfa[y, x] == 1:
                g += raw[y:mh * 6:6, x:mw * 6:6]; n += 1
    span, stats = white - black, {'base': [], 'mid': []}
    for c in range(3):
        y, x = np.argwhere(cfa == c)[0]
        v = raw[y::24, x::24][8:-8, 8:-8]
        lo, hi = np.percentile(v, [50, 99.5])
        stats['mid'].append(round(float(lo - black) / span, 4)); stats['base'].append(round(float(hi - black) / span, 4))
    stats['clip'] = round(100 * float(np.mean(raw[::7, ::5] >= white - 2)), 2)
    hot = []
    if six:
        s = Sensor(raw=raw.ctypes.data, pitch=w, w=w, h=h, period=6, white=white)
        for i in range(36):
            s.cfa[i] = int(cfa[i // 6, i % 6]); s.black[i] = int(round(black))
        s.mul[0] = s.mul[1] = s.mul[2] = 1
        at, val = (ct.c_int * 4096)(), (ct.c_uint16 * 4096)()
        for i in range(library().nr_hot(ct.byref(s), at, val, 4096)):
            hot.append((at[i], 1 if raw[at[i] // w, at[i] % w] > val[i] else -1))
    return {'name': Path(path).name, 'w': w, 'h': h, 'map': np.log(np.maximum(g / n - black, 1)).astype(np.float32), 'hot': hot, **stats}


def box(m, r):
    """mean over (2r+1)x(2r+1), edges repeated"""
    for ax in (0, 1):
        p = np.pad(m, [(r + 1, r) if a == ax else (0, 0) for a in (0, 1)], mode='edge').cumsum(ax, dtype=np.float64)
        n = m.shape[ax]
        m = (np.take(p, range(2 * r + 1, 2 * r + 1 + n), ax) - np.take(p, range(0, n), ax)) / (2 * r + 1)
    return m


wide = lambda m: box(box(m, 7), 7)
stands_out = lambda m: (box(m, 1) - wide(m)).astype(np.float32)


def evidence(maps):
    s = np.stack(maps); m = np.median(s, 0)
    return {'n': len(s), 'med': m.astype(np.float32), 'a': np.median(s[::2], 0).astype(np.float32), 'b': np.median(s[1::2], 0).astype(np.float32),
            'err': (1.25 * 1.4826 * np.median(np.abs(s - m), 0) / np.sqrt(len(s)) + 2e-4).astype(np.float32)}


def pieces(mask):
    """connected groups of blocks, as lists of (y, x)"""
    left = {tuple(p) for p in np.argwhere(mask)}
    while left:
        todo, got = [left.pop()], []
        while todo:
            y, x = todo.pop(); got.append((y, x))
            for q in [(y + j, x + i) for j in (-1, 0, 1) for i in (-1, 0, 1)]:
                if q in left: left.remove(q); todo.append(q)
        yield np.array(got)


def join(groups):
    """all groups in one map, the certain ones counting more"""
    w = [1 / g['err'] ** 2 for g in groups]; t = sum(w)
    return sum(x * g['med'] for x, g in zip(w, groups)) / t, 1 / np.sqrt(t)


def core(m, y, x): return float(m[y - 1:y + 2, x - 1:x + 2].mean())


def agrees(g, y, x):
    """this group alone shows a spot here, in both halves of its frames"""
    return core(g['med'], y, x) < -max(.004, 2.5 * float(g['err'][y, x])) and core(g['a'], y, x) < -.003 and core(g['b'], y, x) < -.003


def spots(own, others):
    pool, found = own + others, []
    h, w = pool[0]['med'].shape
    look = [join(pool)] + ([join(own)] if own and others else []) + [(g['med'], g['err']) for g in own]
    for m, err in look:
        c = (m < -.006) & (m < -5 * err); c[:EDGE] = c[-EDGE:] = 0; c[:, :EDGE] = c[:, -EDGE:] = 0
        if c.mean() > .02: continue   # nothing like single spots
        for p in pieces(c):
            if not 4 <= len(p) <= 700: continue
            y, x = min(p.tolist(), key=lambda q: m[q[0], q[1]]); d = -float(m[y, x])
            (y0, x0), (y1, x1) = p.min(0), p.max(0) + 1
            far = m[max(0, y0 - 9):y1 + 9, max(0, x0 - 9):x1 + 9].copy()
            yy, xx = np.mgrid[max(0, y0 - 9):min(h, y1 + 9), max(0, x0 - 9):min(w, x1 + 9)]
            ring = far[(yy < y0 - 4) | (yy >= y1 + 4) | (xx < x0 - 4) | (xx >= x1 + 4)]
            if d > .25 or np.percentile(np.abs(ring), 90) > .45 * d: continue
            if any(abs(y - q['y']) < 5 and abs(x - q['x']) < 5 for q in found): continue
            votes = sum(agrees(g, y, x) for g in pool)
            if np.median([g['err'][y, x] for g in (own or pool)]) > .03: continue   # dust looks the same on every frame, the edge of the film holder does not
            if votes < (2 if len(pool) > 1 else 1): continue
            mine = [g for g in own if g['n'] >= MIN]
            clear = [g for g in mine if float(g['err'][y, x]) < .3 * d]   # groups that could see it if it were there
            here = [g for g in clear if core(g['med'], y, x) < -.35 * d]
            if clear and not here: continue                                # other rolls have it, this one does not
            if not clear and votes < 3: continue
            src = join(here)[0] if here else m
            t = shape(src, p, y0, x0, y1, x1)
            if t is None or t['drop'] < 1: continue
            found.append({'y': y, 'x': x, 'votes': votes, 'always': bool(clear) and all(core(g['med'], y, x) < -.3 * d for g in mine), **t})
    # several in one line are the edge of the film's own picture, which sits nearly the same on every frame
    line = lambda q, a: sum(abs(q[a] - o[a]) <= 3 for o in found) >= 4
    return sorted((q for q in found if not line(q, 'y') and not line(q, 'x')), key=lambda q: -q['drop'])


def shape(m, p, y0, x0, y1, x1):
    """how much light it takes, block by block. The surroundings it was compared with contain the spot itself: undo that."""
    y0, x0, y1, x1 = max(0, y0 - 2), max(0, x0 - 2), min(m.shape[0], y1 + 2), min(m.shape[1], x1 + 2)
    if (y1 - y0) * (x1 - x0) > 1600: return None
    k = np.zeros(m.shape, np.float32); k[p[:, 0], p[:, 1]] = 1; k = np.minimum(1, box(k, 1) * 3)
    Y, X = slice(max(0, y0 - 30), y1 + 30), slice(max(0, x0 - 30), x1 + 30)
    see, k = np.maximum(-m[Y, X], 0), k[Y, X]; t = k * see
    for _ in range(6): t = k * np.minimum(np.maximum(-m[Y, X] + wide(t), 0), .3)
    a, b = y0 - Y.start, x0 - X.start
    t = t[a:a + y1 - y0, b:b + x1 - x0]
    return {'y0': int(y0), 'x0': int(x0), 'shape': np.round(t * 1e4).astype(int), 'drop': round(100 * (1 - float(np.exp(-t.max()))), 1)}


def load(f):
    with np.load(f) as z: return tuple(int(v) for v in z['size']), [{k: z[f'{k}{i}'] for k in ('n', 'med', 'a', 'b', 'err')} for i in range(int(z['count']))]


def measure(folder, raws, store):
    """reads every raw file once"""
    seen, hits, votes, sizes, own, group = [], {}, {}, {}, [], []
    def close():
        nonlocal group
        if len(group) >= MIN: own.append(evidence(group))
        group = []
    per = -(-len(raws) // -(-len(raws) // GROUP))
    library(); os.environ['OMP_NUM_THREADS'] = '1'
    with mp.get_context('spawn').Pool(2, initializer=os.nice, initargs=(10,)) as pool:
        for i, f in enumerate(pool.imap(frame, map(str, raws))):
            if 'error' in f: print(f['error'], file=sys.stderr)
            else:
                size = (f['w'], f['h']); sizes[size] = sizes.get(size, 0) + 1
                if size == next(iter(sizes)):
                    group.append(stands_out(f['map']))
                    for at, s in f['hot']: hits[at] = hits.get(at, 0) + 1; votes[at] = votes.get(at, 0) + s
                seen.append({k: f[k] for k in ('name', 'clip', 'base', 'mid')})
            if (i + 1) % per == 0: close()
    close()
    if not seen: raise SystemExit('None of the raw files could be read')
    w, h = next(iter(sizes)); frames = sizes[(w, h)]
    tmp = store / f'{folder.name}.tmp.npz'
    np.savez_compressed(tmp, size=[w, h], count=len(own), **{f'{k}{i}': g[k] for i, g in enumerate(own) for k in g}); tmp.replace(store / f'{folder.name}.npz')
    hot = sorted(at for at, c in hits.items() if frames >= 4 and c >= max(3, frames * .25) and abs(votes[at]) == c)
    return {'version': 2, 'rollId': folder.name, 'totalRaws': len(raws), 'w': w, 'h': h, 'frames': seen, 'hot': [[at % w, at // w, 1 if votes[at] > 0 else -1] for at in hot]}


def decide(folder, out, store):
    """what is dust, from this roll and what all the others say"""
    own, others = [], []
    for f in store.glob('*.npz'):
        if f.name.endswith('.tmp.npz'): continue
        size, groups = load(f)
        if size == (out['w'], out['h']): (own if f.stem == folder.name else others).extend(groups)
    dust, seen = spots(own, others) if own or len(others) > 2 else [], out['frames']
    text = [f"NRCAL 2 {out['w']} {out['h']}"] + ['H %d %d %d' % tuple(q) for q in out['hot']]
    text += [f"{'S' if d['always'] else 'M'} {d['x0']} {d['y0']} {d['shape'].shape[1]} {d['shape'].shape[0]} " + ' '.join(map(str, d['shape'].ravel())) for d in dust]
    clipped = [f['name'] for f in seen if f['clip'] > .5]
    say = f"{len(seen)} scans measured. "
    say += f"Sensor dust: {len(dust)} spot{'s' * (len(dust) != 1)}, the darkest takes {dust[0]['drop']}% of the light. " if dust else 'No sensor dust found. ' if own else 'Too few scans to look for sensor dust (12 are needed). '
    say += f"Faulty pixels: {len(out['hot'])}. " + (f"Overexposed: {', '.join(clipped[:8])}{' and more' * (len(clipped) > 8)}." if clipped else 'No scan is overexposed.')
    new = {**out, 'summary': say, 'dust': [{'x': d['x'] * 6 + 3, 'y': d['y'] * 6 + 3, 'drop': d['drop'], 'groups': d['votes'], 'always': d['always']} for d in dust], 'text': '\n'.join(text) + '\n'}
    if {k: v for k, v in out.items() if k != 'updatedAt'} != {k: v for k, v in new.items() if k != 'updatedAt'}:
        new['updatedAt'] = int(time.time() * 1000)
        tmp = folder / '.sensorcal.json.tmp'; tmp.write_text(json.dumps(new, separators=(',', ':'))); tmp.replace(folder / 'sensorcal.json')
    return new


def known(folder):
    try: c = json.loads((folder / 'sensorcal.json').read_text())
    except (OSError, ValueError): return None
    return c if c.get('version') == 2 and 'w' in c else None


def main(folder):
    raws = sorted(p for p in (folder / 'raw').iterdir() if p.suffix.lower() in KINDS and not p.name.startswith('.'))
    if not raws: raise SystemExit('No raw files in this roll')
    store = folder.parent.parent / 'sensor'; store.mkdir(exist_ok=True)
    c = known(folder)
    if not (c and c['totalRaws'] == len(raws) and (store / f'{folder.name}.npz').exists()): c = measure(folder, raws, store)
    print(decide(folder, c, store)['summary'])
    # what this roll shows may settle a spot on another one
    for f in store.glob('*.npz'):
        other = folder.parent / f.stem
        if f.stem != folder.name and known(other): decide(other, known(other), store)


if __name__ == '__main__':
    if len(sys.argv) != 2: raise SystemExit(__doc__)
    main(Path(sys.argv[1]).resolve())
