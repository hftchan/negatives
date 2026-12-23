#!/usr/bin/env python3
"""List the Windows components an app needs and which ones Madeira lacks.

usage: lr-check.py <app folder> <Madeira.ipa>

Reads import tables only; runs nothing and changes nothing. It cannot see DLLs the app
loads by name at run time, or functions Wine exports but has not really implemented.
"""
import sys, struct, zipfile
from pathlib import Path

ARCH = {0x8664: 'arm64ec-windows', 0xAA64: 'aarch64-windows'}   # x64 app, native ARM64 app


class PE:
    def __init__(self, data):
        self.d = data
        if data[:2] != b'MZ': raise ValueError('not a PE file')
        nt = self.u32(0x3C)
        if data[nt:nt + 4] != b'PE\0\0': raise ValueError('not a PE file')
        self.machine, nsec = struct.unpack_from('<HH', data, nt + 4)
        opt = nt + 24
        if struct.unpack_from('<H', data, opt)[0] != 0x20B: raise ValueError('not 64-bit')
        self.base = struct.unpack_from('<Q', data, opt + 24)[0]
        self.dirs = [struct.unpack_from('<II', data, opt + 112 + 8 * i) for i in range(self.u32(opt + 108))]
        s = opt + struct.unpack_from('<H', data, nt + 20)[0]
        self.secs = [struct.unpack_from('<8sIIII', data, s + 40 * i) for i in range(nsec)]

    def u32(self, o): return struct.unpack_from('<I', self.d, o)[0]

    def off(self, rva):
        for _, vsize, va, rsize, raw in self.secs:
            if va <= rva < va + max(vsize, rsize): return raw + rva - va
        raise ValueError('bad RVA')

    def s(self, rva):
        o = self.off(rva); return self.d[o:self.d.index(b'\0', o)].decode('latin1')

    def thunks(self, rva):
        o, out = self.off(rva), set()
        while v := struct.unpack_from('<Q', self.d, o)[0]:
            out.add(f'#{v & 0xFFFF}' if v >> 63 else self.s((v & 0x7FFFFFFF) + 2)); o += 8
        return out

    def imports(self):
        """{dll: (functions, needed to start?)}"""
        out = {}
        for idx, size, name_at, table_at, hard in ((1, 20, 12, 0, True), (13, 32, 4, 16, False)):
            if len(self.dirs) <= idx or not self.dirs[idx][0]: continue
            o = self.off(self.dirs[idx][0])
            while name := self.u32(o + name_at):
                table = self.u32(o + table_at) or self.u32(o + 16)
                dll = self.s(name).lower()
                f, h = out.get(dll, (set(), False))
                out[dll] = (f | self.thunks(table), h or hard); o += size
        return out

    def exports(self):
        if not self.dirs or not self.dirs[0][0]: return set()
        o = self.off(self.dirs[0][0])
        base, nf, nn, funcs, names = struct.unpack_from('<IIIII', self.d, o + 16)
        out = {self.s(self.u32(self.off(names) + 4 * i)) for i in range(nn)}
        fo = self.off(funcs) if nf else 0
        return out | {f'#{base + i}' for i in range(nf) if self.u32(fo + 4 * i)}

    def apisets(self):
        """Windows' virtual DLL names (api-ms-win-...) and the real DLL behind each."""
        sec = next(s for s in self.secs if s[0].rstrip(b'\0') == b'.apiset')
        b = self.d[sec[4]:sec[4] + sec[3]]
        txt = lambda o, n: b[o:o + n].decode('utf-16le').lower()
        count, entries, out = *struct.unpack_from('<II', b, 12), {}
        for i in range(count):
            _, no, _, hashed, vo, vc = struct.unpack_from('<6I', b, entries + 24 * i)
            if vc: out[txt(no, hashed)] = txt(*struct.unpack_from('<II', b, vo + 12))
        return out


def main():
    if len(sys.argv) != 3: sys.exit(__doc__)
    app, ipa = Path(sys.argv[1]), zipfile.ZipFile(sys.argv[2])
    files = {}
    for p in app.rglob('*'):
        if p.suffix.lower() in ('.dll', '.exe') and p.is_file():
            try: files[p] = PE(p.read_bytes())
            except ValueError as e: print(f'skipped {p.name}: {e}')
    if not files: sys.exit('No 64-bit .exe or .dll files found.')

    used, missing = {}, {}
    for machine in {f.machine for f in files.values()}:
        arch = ARCH.get(machine)
        if not arch: print(f'skipped machine type {machine:#x}'); continue
        own = {p.name.lower(): f for p, f in files.items() if f.machine == machine}
        shipped = {Path(n).name.lower(): n for n in ipa.namelist() if f'/{arch}/' in n}
        load = lambda n: PE(ipa.read(shipped[n]))
        sets = load('apisetschema.dll').apisets() if 'apisetschema.dll' in shipped else {}
        cache = {}
        for user, f in own.items():
            for dll, (funcs, hard) in f.imports().items():
                if dll in own: continue
                real = sets.get(dll.removesuffix('.dll').rpartition('-')[0], dll) if dll.startswith(('api-ms-', 'ext-ms-')) else dll
                if real in shipped:
                    if real not in cache: cache[real] = load(real).exports()
                    used.setdefault((arch, real), set()).update(funcs)
                    lack = funcs - cache[real]
                else: lack = funcs or {'(whole DLL)'}
                if lack:
                    m = missing.setdefault((arch, dll, real in shipped), [set(), set(), False])
                    m[0] |= lack; m[1].add(user); m[2] |= hard

    print(f'\nWindows parts used and supplied by Madeira: {len(used)}')
    print('  ' + ' '.join(sorted({d for _, d in used})))
    print(f'\nMissing: {len(missing)}')
    for (arch, dll, partial), (funcs, users, hard) in sorted(missing.items()):
        print(f"  {'CRASHES IF CALLED' if partial else 'BLOCKS START' if hard else 'FAILS WHEN USED'}  {dll} ({'functions' if partial else 'whole DLL'}, {arch})")
        print(f"      needs: {', '.join(sorted(funcs))}\n      used by: {', '.join(sorted(users))}")
    sys.exit(bool(missing))


if __name__ == '__main__':
    main()
