#!/usr/bin/env python3
"""roll_report.py against made-up film, where every fault is known. Needs numpy. python3 test/report.py"""
import json, sys, unittest
from multiprocessing import get_context
from pathlib import Path
import numpy as np
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools'))
import roll_report as R

XT = np.array([[1, 1, 0, 1, 1, 2], [1, 1, 2, 1, 1, 0], [2, 0, 1, 0, 2, 1], [1, 1, 2, 1, 1, 0], [1, 1, 0, 1, 1, 2], [0, 2, 1, 2, 0, 1]])
H, W, BLACK, WHITE = 2112, 3072, 1022, 16383


def smooth(a, sy, sx):
    fy, fx = np.fft.fftfreq(a.shape[0])[:, None], np.fft.rfftfreq(a.shape[1])[None]
    return np.fft.irfft2(np.fft.rfft2(a) * np.exp(-2 * np.pi ** 2 * ((fy * sy) ** 2 + (fx * sx) ** 2)), a.shape)


def scene(seed, busy=False):
    r = np.random.default_rng(seed); big = smooth(r.normal(size=(H, W)), 160, 160); s = .55 + .13 * big / big.std()
    if busy: d = smooth(r.normal(size=(H, W)), 4, 4); s = s + .3 * np.sign(d)
    return s


def film(seed, density, light=.4, blur=(0, 0), side=None, shift=0, grain=.02):
    """one scan: density of the negative, its grain, the blur of the scan, light particles"""
    r = np.random.default_rng(seed); g = smooth(np.random.default_rng(seed // 10).normal(size=(H, W)), 1.1, 1.1); d = density + grain * g / g.std()
    if side: d = np.where(np.arange(W)[None] > .6 * W if side == 'right' else np.arange(W)[None] < .4 * W, smooth(d, 3.5, 3.5), d)
    elif any(blur): d = smooth(d, *blur)
    d = np.roll(d, shift, 1); v = light * 10 ** -d * (WHITE - BLACK)
    v = v + r.normal(size=v.shape) * np.sqrt(np.maximum(v, 1) / R.ELECTRONS)
    raw = np.clip(v + BLACK, 0, WHITE).astype(np.uint16)
    ys, xs = np.linspace(0, H, R.GH + 1).astype(int), np.linspace(0, W, R.GW + 1).astype(int)
    grid = np.array([[d[ys[j]:ys[j + 1], xs[i]:xs[i + 1]].mean() for i in range(R.GW)] for j in range(R.GH)]) - np.log10(light)
    s = {'rim': np.array([light, light, light], np.float32), 'rect': np.array([0, 0, 1, 1.]), 'sides': 4, 'side': np.full((4, 3), light), 'has': np.ones(4, bool), 'grid': np.repeat(grid[:, :, None], 3, 2)}
    return R.examine(raw, XT, BLACK, WHITE, s, {'iso': 160, 'time': .1}), s


def one(j): return film(*(scene(*v) if isinstance(v, tuple) else np.full((H, W), v) if isinstance(v, float) else v for v in j[0]), **j[1])


class Roll(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        p, s = cls.p, cls.s = {}, {}
        jobs = {}
        def put(n, *a, **k): jobs[n] = (a, k)
        for i in range(9): put(f'A{i}.RAF', 1000 + 10 * i, (i,))
        put('B1-moved.RAF', 2000, (20,), blur=(0, 5)); put('B2-soft.RAF', 2010, (21,), blur=(4, 4)); put('B3-right.RAF', 2020, (22,), side='right')
        put('B4-busy.RAF', 2030, (23, True)); put('C1-twin.RAF', 3000, (30,)); put('C2-twin.RAF', 3001, (30,), blur=(2.6, 2.6), shift=20)
        put('D1-twin.RAF', 3100, (31,)); put('D2-twin.RAF', 3101, (31,)); put('E1-blank.RAF', 4000, .02); put('E2-lost.RAF', 4010, (41,), light=3.)
        with get_context('spawn').Pool(3) as pool:
            for n, (a, b) in zip(jobs, pool.map(one, jobs.values(), 1)): p[n], s[n] = a, b
        cls.names = sorted(p); cls.r = R.report(cls.names, p, s, {n: 0 for n in p}, {n: [4, *s[n]['rim']] for n in p})
        cls.at = {t['kind']: [R.short(n) for n in t['photos']] for t in cls.r['todo']}

    def test_faults(self):
        self.assertEqual(self.at['moved'], ['B1-moved']); self.assertEqual(self.at['lean'], ['B3-right']); self.assertEqual(self.at['clipped'], ['E2-lost']); self.assertEqual(self.at['blank'], ['E1-blank'])
        self.assertIn('B2-soft', self.at['soft']); self.assertLessEqual(set(self.at['soft']), {'B2-soft', 'C2-twin'})
        self.assertIn('B3-right (right side)', self.r['summary'])

    def test_map(self):
        self.assertEqual(len(self.r['map']), 9); self.assertEqual(max(self.r['map']), 1); self.assertGreater(min(self.r['map']), .8)

    def test_twins(self):
        self.assertEqual(self.at['better'], ['C1-twin']); self.assertEqual(self.at['twins'], ['D1-twin', 'D2-twin'])

    def test_good_scans_are_left_alone(self):
        for n in self.names:
            if n[0] in 'A' or 'busy' in n: self.assertNotIn('marks', self.r['photos'][n], n)

    def test_blur_is_in_order(self):
        f = [self.p['A3.RAF'], *(film(1030, scene(3), blur=(b, b))[0] for b in (1.5, 3))]
        c, s = R.grain_of([self.p[n] for n in self.names if n[0] == 'A']); v = [R.focus_of(q, c, s)['focus'] for q in f]
        self.assertEqual(v, sorted(v, reverse=True)); self.assertLess(v[2], .5)

    def test_light(self):
        self.assertEqual(self.r['rolls'][0]['light'], 1.0); self.assertEqual(R.advice(.75), 0); self.assertLess(R.advice(.95), 0); self.assertIsNone(R.advice(None))

    def test_text_is_plain_json(self):
        json.dumps(self.r, allow_nan=False); self.assertNotIn('nan', self.r['summary'])

    def test_little_or_nothing(self):
        for n in (1, 2, 5):
            l = self.names[:n]; r = R.report(l, self.p, self.s, {}, {}); json.dumps(r, allow_nan=False); self.assertEqual(r['headline'].split()[0], str(n))
        r = R.report(['X.RAF'], {'X.RAF': {'error': 'bad'}}, {'X.RAF': None}, {}, {}); self.assertEqual(r['todo'][0]['kind'], 'unread')
        r = R.report(self.names, {n: {k: v for k, v in p.items() if k in ('clip', 'iso', 'time')} | {'tiles': p['tiles'][:0]} for n, p in self.p.items()}, {n: None for n in self.names}, {}, {})
        self.assertIn('not measured yet', r['headline'])                               # the film edge was never measured

    def test_cache(self):
        import tempfile
        with tempfile.TemporaryDirectory() as d:
            f = Path(d) / 'c.npz'; self.assertEqual(R.recall(f), {}); R.keep(f, {**self.p, 'bad': {'error': 'x'}}); q = R.recall(f)
            self.assertEqual(sorted(q), self.names); self.assertTrue(np.allclose(q[self.names[0]]['tiles'], self.p[self.names[0]]['tiles'], rtol=2e-3))
            f.write_bytes(f.read_bytes()[:900]); self.assertEqual(R.recall(f), {})


if __name__ == '__main__': unittest.main()
