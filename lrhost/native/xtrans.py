# LibRaw works through an X-Trans picture in rows of tiles, on several cores only with OpenMP, which iPhones lack. Give the same loop to nr_parallel instead.
import sys
f=sys.argv[1];s=open(f).read()
if 'nr_parallel' not in s:
    a=s.index('#if defined(LIBRAW_USE_OPENMP)\n  int buffer_count');b=s.index('ushort(*rgb)[LIBRAW_AHD_TILE][LIBRAW_AHD_TILE][3], (*rix)[3];',a);e=s.index('#ifdef LIBRAW_USE_OPENMP\n#pragma omp barrier',b);z=s.index('free_omp_buffers(buffers, buffer_count);',e)
    loop=s[b:e].rstrip();assert loop.endswith('}')
    s=s[:a]+'''  size_t buffer_size = LIBRAW_AHD_TILE * LIBRAW_AHD_TILE * (ndir * 11 + 6);
  char** buffers = malloc_omp_buffers(16, buffer_size);
  auto tiles = [&](int index, int worker) {
        int top = 3 + index * (LIBRAW_AHD_TILE - 16);
        char* buffer = buffers[worker];
        '''+loop[:-1]+'''};
  nr_parallel((height - 19 - 3 + LIBRAW_AHD_TILE - 16 - 1) / (LIBRAW_AHD_TILE - 16), [](void *f, int i, int w) { (*(decltype(tiles) *)f)(i, w); }, &tiles);
    '''+s[z:].replace('buffer_count','16',1)
    s=s.replace('#include "../../internal/dcraw_defs.h"','#include "../../internal/dcraw_defs.h"\nextern "C" { extern int nr_cores; void nr_parallel(int n, void (*f)(void *, int, int), void *ctx); }',1);open(f,'w').write(s)
