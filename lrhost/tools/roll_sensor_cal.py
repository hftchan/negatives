#!/usr/bin/env python3
"""
Native per-roll sensor dust & persistent hot-pixel calibration runner.
Uses our compiled C99 optics.c / xfilm.c engine (nr_sensor_roll_*) strictly read-only
against <roll_dir>/raw/*.RAF and writes <roll_dir>/sensorcal.json.
"""
import base64, ctypes as ct, json, os, subprocess, sys, time, zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
C_DIR = ROOT / 'native' / 'c'
SO_PATH = Path.home() / '.cache' / 'lr-work' / 'libnegatives_optics.so'

class NRSensor(ct.Structure):
    _fields_ = [
        ('raw', ct.c_void_p), ('base', ct.c_void_p),
        ('base_bytes', ct.c_size_t), ('base_offset', ct.c_size_t),
        ('pitch', ct.c_int), ('w', ct.c_int), ('h', ct.c_int), ('period', ct.c_int),
        ('cfa', ct.c_ubyte * 36), ('black', ct.c_uint * 36), ('white', ct.c_uint),
        ('mul', ct.c_float * 3), ('scale', ct.c_float * 3), ('cam', ct.c_float * 9), ('crop', ct.c_int * 4),
    ]

class NRSensorCal(ct.Structure):
    _fields_ = [
        ('w', ct.c_int), ('h', ct.c_int), ('map_w', ct.c_int), ('map_h', ct.c_int),
        ('frames', ct.c_int), ('dust_spots', ct.c_int), ('max_drop_pct', ct.c_float),
        ('dust_gain', ct.POINTER(ct.c_float)), ('hot_n', ct.c_int), ('hot_at', ct.POINTER(ct.c_int)),
    ]

def ensure_lib():
    SO_PATH.parent.mkdir(parents=True, exist_ok=True)
    sources = [C_DIR / n for n in ('optics.c', 'xfilm.c', 'render.c', 'xtrans.c')]
    newest = max(p.stat().st_mtime for p in sources + [C_DIR / 'optics.h', C_DIR / 'native.h'])
    if not SO_PATH.exists() or SO_PATH.stat().st_mtime < newest:
        tmp = SO_PATH.with_suffix('.tmp.so')
        cmd = [
            'cc', '-O3', '-shared', '-fPIC', '-std=gnu11', f'-I{C_DIR}',
            *[str(s) for s in sources], '-lm', '-lpthread', '-o', str(tmp),
        ]
        subprocess.run(cmd, check=True)
        tmp.replace(SO_PATH)
    lib = ct.CDLL(str(SO_PATH))
    lib.nr_sensor_roll_begin.restype = ct.c_void_p
    lib.nr_sensor_roll_add.argtypes = [ct.c_void_p, ct.POINTER(NRSensor)]
    lib.nr_sensor_roll_finish.argtypes = [ct.c_void_p, ct.POINTER(NRSensorCal)]
    lib.nr_sensor_roll_free.argtypes = [ct.c_void_p]
    lib.nr_sensor_cal_free.argtypes = [ct.POINTER(NRSensorCal)]
    return lib

def calibrate_roll(roll_dir: Path, max_frames: int = 36):
    import numpy as np
    import rawpy

    raw_dir = roll_dir / 'raw'
    rafs = sorted(p for p in raw_dir.iterdir() if p.is_file() and p.suffix.lower() in ('.raf', '.dng', '.arw', '.nef', '.cr2', '.cr3', '.orf', '.rw2')) if raw_dir.exists() else []
    if not rafs:
        raise RuntimeError('No RAW files in roll')

    step = max(1, len(rafs) // max_frames)
    sample = rafs[::step][:max_frames]
    lib = ensure_lib()

    acc = None
    sw = sh = 0
    t0 = time.time()
    used = 0
    for f in sample:
        try:
            with rawpy.imread(str(f)) as r:
                raw = np.ascontiguousarray(r.raw_image_visible, dtype=np.uint16)
                h, w = raw.shape
                if acc is None:
                    sw, sh = w, h
                    acc = lib.nr_sensor_roll_begin(w, h)
                    if not acc:
                        raise RuntimeError('nr_sensor_roll_begin failed')
                elif w != sw or h != sh:
                    continue
                cfa_vis = r.raw_colors_visible
                period = 6 if r.raw_pattern.shape == (6, 6) else 2
                s = NRSensor()
                s.raw = raw.ctypes.data
                s.pitch = w
                s.w = w
                s.h = h
                s.period = period
                blk = int(round(float(np.mean(r.black_level_per_channel))))
                for y in range(6):
                    for x in range(6):
                        c = int(cfa_vis[y % period, x % period])
                        s.cfa[y * 6 + x] = 1 if c == 3 else (c if c < 3 else 1)
                        s.black[y * 6 + x] = blk
                s.white = int(r.white_level) if r.white_level > 0 else 16383
                s.mul[0] = s.mul[1] = s.mul[2] = 1.0
                if lib.nr_sensor_roll_add(acc, ct.byref(s)) == 1:
                    used += 1
        except Exception:
            continue

    if not acc or used == 0:
        if acc:
            lib.nr_sensor_roll_free(acc)
        raise RuntimeError('Could not read any valid RAW frames in roll')

    cal = NRSensorCal()
    ok = lib.nr_sensor_roll_finish(acc, ct.byref(cal))
    lib.nr_sensor_roll_free(acc)
    if not ok:
        raise RuntimeError('nr_sensor_roll_finish failed')

    try:
        hot_pixels = [[int(cal.hot_at[i] % cal.w), int(cal.hot_at[i] // cal.w)] for i in range(cal.hot_n)]
        mp = cal.map_w * cal.map_h
        gain_f = np.ctypeslib.as_array(cal.dust_gain, shape=(mp,))
        # Compact fixed-point uint16 (1.0000 -> 10000), zlib compressed (~20-60 KB per roll!)
        gain_u16 = np.clip(np.round(gain_f * 10000.0), 10000, 15000).astype('<u2')
        dust_b64 = base64.b64encode(zlib.compress(gain_u16.tobytes(), level=6)).decode('ascii')
        payload = {
            'version': 1,
            'rollId': roll_dir.name,
            'updatedAt': int(time.time() * 1000),
            'elapsedSec': round(time.time() - t0, 2),
            'w': cal.w,
            'h': cal.h,
            'mapW': cal.map_w,
            'mapH': cal.map_h,
            'framesSampled': cal.frames,
            'totalRaws': len(rafs),
            'dustCells': cal.dust_spots,
            'maxDropPct': round(float(cal.max_drop_pct), 2),
            'hotCount': len(hot_pixels),
            'hotPixels': hot_pixels,
            'dustGainScale': 10000,
            'dustGainZlibU16': dust_b64,
        }
    finally:
        lib.nr_sensor_cal_free(ct.byref(cal))

    out = roll_dir / 'sensorcal.json'
    tmp = roll_dir / '.sensorcal.json.tmp'
    tmp.write_text(json.dumps(payload, separators=(',', ':')))
    tmp.replace(out)
    print(json.dumps({k: v for k, v in payload.items() if k != 'dustGainZlibU16'}))

if __name__ == '__main__':
    if len(sys.argv) < 2:
        print('Usage: roll_sensor_cal.py <roll_dir>', file=sys.stderr)
        sys.exit(2)
    calibrate_roll(Path(sys.argv[1]))
