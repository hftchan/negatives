#include "native.h"
#include <stdlib.h>
#include <zlib.h>
uint8_t *nr_inflate(const uint8_t *b, size_t n, size_t *out) { size_t cap = n * 4 + 65536; uint8_t *o = malloc(cap); z_stream z = {0}; if (!o || inflateInit(&z)) return 0; z.next_in = (Bytef *)b; z.avail_in = (uInt)n; int r; do { if (z.total_out == cap) { uint8_t *q = realloc(o, cap *= 2); if (!q) break; o = q; } z.next_out = o + z.total_out; z.avail_out = (uInt)(cap - z.total_out); r = inflate(&z, Z_NO_FLUSH); } while (r == Z_OK); inflateEnd(&z); if (r != Z_STREAM_END) { free(o); return 0; } *out = z.total_out; return o; }
