#!/usr/bin/env python3
# test/android.py <apk> <raw file> <server url as seen from here> <out dir> : uses the Android app on a running emulator the way a person does
# (open a roll, turn photos, split films, edit) and checks what the phone and the mini PC really stored after every step.
import json, os, re, subprocess, sys, time, traceback, urllib.request, xml.etree.ElementTree as ET
apk, raw, server, out = sys.argv[1:5]
APP, ROLL = 'local.lrhost.negatives', 'emulator1'
os.makedirs(out, exist_ok=True)
results = []

def adb(*a, text=True, check=False, timeout=90):
    r = subprocess.run(['adb', *a], capture_output=True, timeout=timeout)
    if check and r.returncode: raise RuntimeError(f"adb {' '.join(a)}: {r.stderr.decode(errors='replace')}{r.stdout.decode(errors='replace')}")
    return r.stdout.decode(errors='replace') if text else r.stdout

def web(path, body=None):
    q = urllib.request.Request(server + path, data=body if body is None or isinstance(body, bytes) else json.dumps(body).encode(), method='POST' if body is not None else 'GET')
    return urllib.request.urlopen(q, timeout=60).read()
def cloud(): return json.loads(web(f'/sync/roll?id={ROLL}'))
def phone():
    t = adb('exec-out', 'run-as', APP, 'cat', f'files/Negatives/d/s/{ROLL}.json')
    return json.loads(t) if t.startswith('{') else {'photos': {}}

def shot(name):
    with open(f'{out}/{name}.png', 'wb') as f: f.write(adb('exec-out', 'screencap', '-p', text=False))

def nodes():
    for _ in range(6):
        adb('shell', 'uiautomator', 'dump', '/sdcard/u.xml')
        t = adb('exec-out', 'cat', '/sdcard/u.xml')
        try:
            l = []
            for n in ET.fromstring(t[t.index('<?xml'):]).iter('node'):
                b = list(map(int, re.findall(r'\d+', n.get('bounds'))))
                l.append((n.get('text') or '', n.get('content-desc') or '', ((b[0] + b[2]) // 2, (b[1] + b[3]) // 2)))
            return l
        except (ValueError, ET.ParseError): time.sleep(1)
    return []
def labels(): return [x for t, d, _ in nodes() for x in (t, d) if x]
def find(what):
    for t, d, at in nodes():
        if any(re.fullmatch(what, x) for x in (t, d) if x): return at
def wait(f, what, secs=60):
    end = time.time() + secs
    while True:
        try: r = f()
        except (urllib.error.URLError, json.JSONDecodeError, KeyError): r = None
        if r: return r
        if time.time() > end: raise RuntimeError(f'{what}: not within {secs} s')
        time.sleep(1)
def lit():
    """How much of the picture area is not black, 0..1. Labels cannot tell whether the photo is really drawn."""
    b = adb('exec-out', 'screencap', text=False); w, h = int.from_bytes(b[:4], 'little'), int.from_bytes(b[4:8], 'little')
    px = b[len(b) - w * h * 4:]; n = seen = 0
    for y in range(h * 14 // 100, h * 47 // 100, 23):
        for x in range(9, w, 31):
            o = (y * w + x) * 4; n += 1; seen += max(px[o:o + 3]) > 24
    return seen / n
def drawn(what):
    try: return wait(lambda: lit() > .1, f'{what} drawn (not black)', 45)
    finally: shot(re.sub(r'\W+', '-', what))
def alive():
    if not adb('shell', 'pidof', APP).strip(): raise RuntimeError('the app is gone')
def tap(what, secs=30, hold=False):
    x, y = map(str, wait(lambda: find(what), f'"{what}" on the screen', secs))
    if hold: adb('shell', 'input', 'swipe', x, y, x, y, '900')
    else: adb('shell', 'input', 'tap', x, y)
    time.sleep(.8)

def step(name):
    def run(f):
        t = time.time()
        try: note = f() or ''; alive(); ok = True
        except Exception as e: note = f'{type(e).__name__}: {e}'; ok = False; traceback.print_exc()
        i = len(results) + 1
        try: shot(f'{i:02d}-' + re.sub(r'\W+', '-', name.lower()))
        except Exception as e: note += f' (no screenshot: {e})'
        if not ok:
            try: note += ' | on screen: ' + ' / '.join(labels()[:30])
            except Exception: pass
        results.append((ok, name, note)); print('ok  ' if ok else 'FAIL', name, f'{time.time() - t:.0f}s', note, flush=True)
    return run

names = [f'E{i}.RAF' for i in range(1, 5)]
data = open(raw, 'rb').read()
web(f'/sync/roll?id={ROLL}', {'id': ROLL, 'name': 'Emulator', 'updatedAt': 1000, 'nameUpdatedAt': 1000, 'photos': {n: {'rot': 0, 'turned': False, 'snap': None, 'angle': 0, 'stretch': 0, 'updatedAt': 1000} for n in names}})
for n in names: web(f'/sync/raw?roll={ROLL}&name={n}', data)
for k in ('window_animation_scale', 'transition_animation_scale', 'animator_duration_scale'): adb('shell', 'settings', 'put', 'global', k, '0')
adb('install', '-r', '-g', apk, check=True, timeout=300)
adb('logcat', '-c')

@step('The app starts and finds the roll on the mini PC')
def _():
    adb('shell', 'am', 'start', '-n', f'{APP}/.MainActivity', check=True)
    wait(lambda: find('Emulator'), 'the roll', 120)

@step('Opening the roll loads previews and Download All fetches the originals')
def _():
    tap('Emulator')
    wait(lambda: find('Download All.*') and find('Choose Photos') and find('Edit previews'), 'download controls', 60)
    wait(lambda: find('E1, not downloaded, not edited'), 'thumbnail before RAW', 60)
    tap('Download All.*')
    wait(lambda: sum(bool(re.match(r'E\d, (not )?edited', x)) for x in labels()) == 4, 'four photos', 240)

@step('It finds out which way is up, the film and an automatic print, and calls none of it an edit')
def _():
    def ready():
        p = phone()['photos']
        return len(p) == 4 and all(len(v.get('look', [])) == 4 and 'film' in v and v.get('auto') for v in p.values()) and p
    p = wait(ready, 'what was found out', 300)
    tops = [max(range(4), key=lambda i: v['look'][i]) for v in p.values()]
    assert tops == [0] * 4, f'this photo is upright as it is, found {tops}: {p["E1.RAF"]["look"]}'
    assert all(v['rot'] == 0 and not v['turned'] for v in p.values()), p
    assert len({v['film'] for v in p.values()}) == 1
    time.sleep(3)
    marks = [x for x in labels() if re.match(r'E\d, ', x)]
    assert all('not edited' in x for x in marks), marks
    return 'chance of upright ' + str(round(2.718281828 ** p['E1.RAF']['look'][0], 3))

@step('Turning a photo by hand marks it and reaches the mini PC')
def _():
    tap('E2, not edited', hold=True); shot('menu'); tap('Rotate')
    wait(lambda: find('E2, edited'), 'the mark')
    v = wait(lambda: (lambda v: v['rot'] == 1 and v)(cloud()['photos']['E2.RAF']), 'the turn on the mini PC', 30)
    assert v['turned'] is True, v
    assert all(phone()['photos'][n]['rot'] == 0 for n in names if n != 'E2.RAF'), 'the others must stay upright'

@step('Turn Upright puts it back')
def _():
    tap('E2, edited', hold=True); tap('Turn Upright')
    v = wait(lambda: (lambda v: v['rot'] == 0 and v)(cloud()['photos']['E2.RAF']), 'upright on the mini PC', 30)
    assert v['turned'] is False, v
    wait(lambda: find('E2, not edited'), 'no mark')

@step('A new film starts where you say, and can be named')
def _():
    tap('E3, not edited', hold=True); tap('A New Film Starts Here')
    wait(lambda: find('Roll 1') and find('Roll 2'), 'two films')
    wait(lambda: cloud().get('films') == {'E3.RAF': ''}, 'the film on the mini PC', 30)
    tap('Options for Roll 2'); tap('Name This Film')
    # in small pieces: Android throws away key presses older than 10 s, and the emulator needs about 1 s to draw each letter
    for piece, so_far in (('Kod', 'Kod'), ('ak', 'Kodak'), ('%sGo', 'Kodak Go'), ('ld', 'Kodak Gold')):
        adb('shell', 'input', 'text', piece); wait(lambda: find(so_far), f'the typed name up to "{so_far}"', 30)
    tap('Save')
    wait(lambda: find('Kodak Gold'), 'the name')
    wait(lambda: cloud().get('films') == {'E3.RAF': 'Kodak Gold'}, 'the name on the mini PC', 30)

@step('An edit from another device shows up by itself')
def _():
    v = cloud()['photos']['E4.RAF']
    v.update(rot=3, turned=True, updatedAt=int(time.time() * 1000) + 1000)
    web(f'/sync/roll?id={ROLL}&part=1', {'id': ROLL, 'photos': {'E4.RAF': v}})
    wait(lambda: find('E4, edited'), 'the mark of the other device', 40)
    assert phone()['photos']['E4.RAF']['rot'] == 3

@step('Only edited photos can be shown')
def _():
    tap('More'); shot('more'); tap('Edited')
    wait(lambda: [x for x in labels() if re.match(r'E\d, ', x)] == ['E4, edited'], 'only E4')
    tap('More'); tap('All Photos')
    wait(lambda: find('E1, not edited'), 'all photos')

@step('Without the originals the grid shows previews from the mini PC')
def _():
    tap('More'); tap('Remove Downloads Only')
    wait(lambda: find('E1, not downloaded, not edited') and find('E4, not downloaded, edited'), 'photos on the mini PC', 60)
    wait(lambda: 'jpg' in adb('exec-out', 'run-as', APP, 'cat', f'files/Negatives/d/p/{ROLL}-v3.json')[:400], 'the previews', 60)
    time.sleep(3)

@step('A photo opens and can be converted')
def _():
    tap('E1, not downloaded, not edited')
    wait(lambda: find('Film Lab.*|Convert|Edit'), 'the editor', 120); drawn('editor'); alive()
    adb('shell', 'input', 'keyevent', 'BACK'); time.sleep(2)
    wait(lambda: find('E1, not edited'), 'the photo on the phone', 60)
    tap('E1, not edited') # now it is on the phone and opens at once
    wait(lambda: find('Film Lab.*'), 'the editor', 60); drawn('editor again')
    adb('shell', 'input', 'keyevent', 'BACK'); wait(lambda: find('E1, not edited'), 'the grid', 60)
    tap('E1, not edited', hold=True); tap('Convert')
    wait(lambda: find('Apply|Done'), 'the sliders', 90)
    try: drawn('film lab')
    except RuntimeError: tap('Classic'); time.sleep(8); shot('film-lab-classic'); raise
    tap('Apply|Done')
    v = wait(lambda: (lambda v: v.get('filmLab') and v)(cloud()['photos']['E1.RAF']), 'the conversion on the mini PC', 60)
    assert '"print"' in v['filmLab'], v['filmLab'][:200]
    adb('shell', 'input', 'keyevent', 'BACK'); time.sleep(1)
    wait(lambda: find('E1, converted'), 'the mark')

@step('Dust is tapped away in the Repair tab and can come back')
def _():
    tap('E1, converted'); tap('Edit', 60); tap('Repair', 60); tap('Dust', 60)
    w, h = map(int, re.findall(r'(\d+)x(\d+)', adb('shell', 'wm', 'size'))[-1])
    def spot(x, y): adb('shell', 'input', 'tap', str(int(w * x)), str(int(h * y))); time.sleep(1)
    spot(.45, .3); wait(lambda: find('1 mark removed'), 'the first mark', 30); shot('dust')
    spot(.6, .34); wait(lambda: find('2 marks removed'), 'the second mark', 30)
    spot(.6, .34); wait(lambda: find('1 mark removed'), 'a tap on the ring brings it back', 30)
    tap('Hair'); spot(.35, .27); wait(lambda: find('Now tap the other end.'), 'the first end', 30)
    spot(.55, .33); wait(lambda: find('2 marks removed'), 'the hair', 30); time.sleep(2); drawn('dust and hair')
    tap('Undo Last'); wait(lambda: find('1 mark removed'), 'undo', 30)
    tap('Apply|Done')
    v = wait(lambda: (lambda v: 'NegativesDust' in (v.get('snap') or '') and v)(cloud()['photos']['E1.RAF']), 'the mark on the mini PC', 60)
    m = re.search(r'NegativesDust"?\]?\s*=\s*"([^"]*)"', v['snap'])
    assert m and len(m[1].split()) == 6, v['snap'][:300]
    adb('shell', 'input', 'keyevent', 'BACK'); time.sleep(1)
    wait(lambda: find('E1, converted'), 'the grid')
    return m[1]

@step('Curve, detail, dodge and burn, and undo')
def _():
    def tab(name):
        # the row of tabs scrolls: bring the later ones on
        for _ in range(4):
            if find(name): break
            at = find('Light') or find('Curve') or find('Detail')
            if at: adb('shell', 'input', 'swipe', str(at[0] + 250), str(at[1]), str(max(5, at[0] - 350)), str(at[1]), '300')
            time.sleep(1)
        tap(name)
    def tapdown(name):
        # further down in the panel
        for _ in range(5):
            if find(name): break
            adb('shell', 'input', 'swipe', str(w // 2), str(h * 86 // 100), str(w // 2), str(h * 72 // 100), '400'); time.sleep(1)
        tap(name)
    w, h = map(int, re.findall(r'(\d+)x(\d+)', adb('shell', 'wm', 'size'))[-1])
    tap('E1, converted'); tap('Edit', 60); wait(lambda: find('Histogram. [0-9].*'), 'the histogram', 60)
    before = find('Histogram. [0-9].*'); assert before
    tab('Curve'); tap('Start From'); tap('Faded blacks'); wait(lambda: find('All curve, 4 points'), 'the curve', 30); drawn('curve')
    tap('Undo'); wait(lambda: find('All curve, 2 points'), 'undo', 30)
    tap('Redo'); wait(lambda: find('All curve, 4 points'), 'redo', 30)
    tab('Detail'); tapdown('True Grain'); drawn('detail')
    tab('Dodge/Burn'); tap('Circle'); at = wait(lambda: find('Middle'), 'the dots on the photo', 30); wait(lambda: find('Exposure'), 'its sliders', 30); drawn('burn')
    adb('shell', 'input', 'swipe', str(at[0]), str(at[1]), str(at[0] + 90), str(at[1] + 40), '600'); time.sleep(1)
    to = wait(lambda: find('Middle'), 'the dot after the drag', 30)
    assert abs(to[0] - at[0] - 90) < 40 and abs(to[1] - at[1] - 40) < 40, f'dragged from {at} to {to}'
    tap('Apply|Done')
    v = wait(lambda: (lambda v: 'NegativesPrint' in (v.get('snap') or '') and v)(cloud()['photos']['E1.RAF']), 'the tools on the mini PC', 60)
    m = re.search(r'NegativesPrint"?\]?\s*=\s*"([^"]*)"', v['snap'])
    assert m and 'curve=0.0000,0.0700' in m[1] and ';light=1,' in m[1] and ';real=1' in m[1], v['snap'][:400]
    assert m[1] in v['filmLab'].replace('\\/', '/'), 'the recipe and the settings must say the same'
    adb('shell', 'input', 'keyevent', 'BACK'); time.sleep(1)
    wait(lambda: find('E1, converted'), 'the grid')
    return m[1]

@step('The roll report is made on the mini PC and shown')
def _():
    if not find('More'): adb('shell', 'input', 'keyevent', 'BACK'); time.sleep(2)
    tap('More'); tap('Roll Report')
    head = wait(lambda: next((x for x in labels() if re.match(r'4 scans (measured|read)', x)), None), 'the headline', 240)
    wait(lambda: find('Dust on the Camera Sensor') and find('Roll 1'), 'dust and rolls', 20)
    shot('report')
    adb('shell', 'input', 'keyevent', 'BACK'); wait(lambda: find('More'), 'the album again', 20)
    return head

@step('Without a connection it says so, and it recovers by itself')
def _():
    adb('shell', 'cmd', 'connectivity', 'airplane-mode', 'enable')
    try: wait(lambda: find('No internet connection.*') and find('Try Again'), 'the reason', 60); shot('no-connection')
    finally: adb('shell', 'cmd', 'connectivity', 'airplane-mode', 'disable')
    wait(lambda: not find('No internet connection.*'), 'the connection', 120)

@step('A download that loses its connection goes on by itself')
def _():
    tap('More'); tap('Remove Downloads Only')
    wait(lambda: find('E1, not downloaded.*') and find('Download All.*'), 'photos on the mini PC', 60)
    adb('shell', 'cmd', 'connectivity', 'airplane-mode', 'enable'); time.sleep(3)
    try: tap('Download All.*'); time.sleep(12)
    finally: adb('shell', 'cmd', 'connectivity', 'airplane-mode', 'disable')
    wait(lambda: sum(bool(re.match(r'E\d, (converted|(not )?edited)', x)) for x in labels()) == 4, 'four photos', 240)
    left = adb('shell', 'run-as', APP, 'ls', '-A', f'files/Negatives/d/raw/{ROLL}').split()
    assert sorted(left) == names, left

@step('Everything is still there after a restart')
def _():
    time.sleep(2); adb('shell', 'am', 'force-stop', APP)
    adb('shell', 'am', 'start', '-n', f'{APP}/.MainActivity', check=True)
    wait(lambda: find('Emulator'), 'the roll', 120); time.sleep(6) # a screen that is still opening takes no taps
    tap('Emulator')
    wait(lambda: find('E1, converted') and find('Kodak Gold') and find('E4, (not downloaded, )?edited'), 'marks and film names', 90)

log = adb('logcat', '-d', timeout=120)
open(f'{out}/logcat.txt', 'w').write(log)
crash = re.findall(r'(?:FATAL EXCEPTION|Fatal signal|ANR in local).*(?:\n.*){0,14}', log)
if crash: results.append((False, 'No crash in the log', crash[0][:1500])); print('FAIL crash\n' + '\n'.join(crash)[:6000])
bad = [r for r in results if not r[0]]
with open(f'{out}/summary.md', 'w') as f:
    f.write(f'## Android app on an emulator: {len(results)} steps, {len(bad)} failed\n' + ''.join(f"- {'✅' if ok else '❌'} {n}{': ' + str(note)[:600] if note else ''}\n" for ok, n, note in results))
print(open(f'{out}/summary.md').read())
sys.exit(1 if bad else 0)
