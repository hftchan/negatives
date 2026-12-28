// Lossless JPEG (ITU T.81 process 14), the compression DNG files use for sensor data. 16-bit, two interleaved components, one tile per call.
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
typedef struct { uint8_t *p, *end; uint64_t acc; int n; } W;
static inline void bits(W *w, uint32_t v, int n) { w->acc = w->acc << n | v; w->n += n; while (w->n >= 8) { uint8_t b = (uint8_t)(w->acc >> (w->n -= 8)); *w->p++ = b; if (b == 255) *w->p++ = 0; } }
static uint8_t *u16be(uint8_t *p, int v) { p[0] = v >> 8; p[1] = v; return p + 2; }
static inline int cat(int d) { unsigned a = d < 0 ? -d : d; return a ? 32 - __builtin_clz(a) : 0; }
/* code lengths (at most 16) for 17 symbols, as in T.81 annex K */
static void huff(const uint32_t *f0, uint8_t *bitsn, uint8_t *vals, uint16_t *code, uint8_t *len) {
  uint64_t f[18]; int size[18] = {0}, next[18], cnt[40] = {0}; for (int i = 0; i < 17; i++) f[i] = f0[i]; f[17] = 1; for (int i = 0; i < 18; i++) next[i] = -1;
  for (;;) { int a = -1, b = -1; for (int i = 0; i < 18; i++) if (f[i] && (a < 0 || f[i] <= f[a])) a = i; for (int i = 0; i < 18; i++) if (f[i] && i != a && (b < 0 || f[i] <= f[b])) b = i; if (b < 0) break;
    f[a] += f[b]; f[b] = 0; for (size[a]++; next[a] >= 0; ) { a = next[a]; size[a]++; } next[a] = b; for (size[b]++; next[b] >= 0; ) { b = next[b]; size[b]++; } }
  for (int i = 0; i < 18; i++) if (size[i]) cnt[size[i]]++;
  for (int i = 39; i > 16; i--) while (cnt[i] > 0) { int j = i - 2; while (!cnt[j]) j--; cnt[i] -= 2; cnt[i - 1]++; cnt[j + 1] += 2; cnt[j]--; }
  int i = 16; while (!cnt[i]) i--; cnt[i]--; for (int k = 1; k <= 16; k++) bitsn[k - 1] = cnt[k];
  int n = 0; for (int s = 1; s < 40; s++) for (int k = 0; k < 17; k++) if (size[k] == s) vals[n++] = k;
  int c = 0, q = 0; memset(len, 0, 17); for (int s = 1; s <= 16; s++) { for (int k = 0; k < cnt[s]; k++, q++) { code[vals[q]] = c++; len[vals[q]] = s; } c <<= 1; }
}
/* src: first pixel; pitch in pixels; w must be even. Uses caller-supplied scratch buffer t (w*h uint16_t). Returns bytes written. */
static int lj_tile(const uint16_t *src, int pitch, int w, int h, int fw, int fh, uint8_t *out, int cap, uint16_t *t) {
  if (cap < 128) return -2;  /* two Huffman tables and the frame and scan headers */
  /* Repeat the last pair at partial tile edges. Only one pixel or row
     may remain, in which case there is no preceding pair to read. */
  for (int y = 0; y < h; y++) {
    int sy = y < fh ? y : fh == 1 ? 0 : fh - 2 + ((y - fh) & 1);
    uint16_t *r = t + (size_t)y * w;
    memcpy(r, src + (size_t)sy * pitch, (size_t)fw * 2);
    for (int x = fw; x < w; x++) r[x] = r[x == 1 ? 0 : x - 2];
  }
  uint32_t f[2][17] = {{0}}; int half = w / 2;
#define PRED(c, x, y) ((x) ? r[2 * (x) + (c) - 2] : (y) ? r[(c) - w] : 32768)
  for (int y = 0; y < h; y++) { const uint16_t *r = t + (size_t)y * w; for (int x = 0; x < half; x++) for (int c = 0; c < 2; c++) f[c][cat((int16_t)(r[2 * x + c] - PRED(c, x, y)))]++; }
  uint8_t bn[2][16], vl[2][17], len[2][17]; uint16_t code[2][17]; for (int c = 0; c < 2; c++) huff(f[c], bn[c], vl[c], code[c], len[c]);
  uint8_t *p = out; p = u16be(p, 0xFFD8); p = u16be(p, 0xFFC3); p = u16be(p, 14); *p++ = 16; p = u16be(p, h); p = u16be(p, half); *p++ = 2; for (int c = 0; c < 2; c++) { *p++ = c; *p++ = 0x11; *p++ = 0; }
  for (int c = 0; c < 2; c++) { int n = 0; for (int i = 0; i < 16; i++) n += bn[c][i]; p = u16be(p, 0xFFC4); p = u16be(p, 19 + n); *p++ = c; memcpy(p, bn[c], 16); p += 16; memcpy(p, vl[c], n); p += n; }
  p = u16be(p, 0xFFDA); p = u16be(p, 10); *p++ = 2; for (int c = 0; c < 2; c++) { *p++ = c; *p++ = c << 4; } *p++ = 1; *p++ = 0; *p++ = 0;
  W b = {p, out + cap, 0, 0};
  for (int y = 0; y < h; y++) { const uint16_t *r = t + (size_t)y * w; if (b.end - b.p < w * 8 + 4) return -2;
    for (int x = 0; x < half; x++) for (int c = 0; c < 2; c++) { int d = (int16_t)(r[2 * x + c] - PRED(c, x, y)), k = cat(d); bits(&b, code[c][k], len[c][k]); if (k && k < 16) bits(&b, (d < 0 ? d - 1 : d) & ((1u << k) - 1), k); } }
  if (b.n) bits(&b, (1 << (8 - b.n)) - 1, 8 - b.n); p = u16be(b.p, 0xFFD9); return p - out;
}
/* whole picture as tw x th tiles, one after another; counts[i] = bytes of tile i. Returns the total, or a negative error. */
int lj_image(const uint16_t *src, int pitch, int w, int h, int tw, int th, uint8_t *out, int cap, uint32_t *counts) {
  if (!src || !out || !counts || w <= 0 || h <= 0 || pitch < w ||
      tw < 2 || (tw & 1) || tw > 65534 || th < 1 || th > 65535 ||
      (size_t)tw > SIZE_MAX / 2 / th) return -1;
  uint16_t *t = malloc((size_t)tw * th * 2); if (!t) return -1;
  int at = 0, i = 0; for (int y = 0; y < h; y += th) for (int x = 0; x < w; x += tw) { int n = lj_tile(src + (size_t)y * pitch + x, pitch, tw, th, w - x < tw ? w - x : tw, h - y < th ? h - y : th, out + at, cap - at, t); if (n < 0) { free(t); return n; } if (n & 1) out[at + n++] = 0; counts[i++] = n; at += n; } free(t); return at;
}
