// LibRaw for the browser: unpack the sensor data and describe it. No demosaicing: Lightroom does that.
#include <emscripten.h>
#include <string.h>
#include "libraw/libraw.h"
/** LibRaw, with a DNG's own picture area made visible */
struct Raw : LibRaw { const ushort *area() { for (unsigned i = 0; i < libraw_internal_data.identify_data.tiff_nifds; i++) { auto &g = tiff_ifd[i].dng_levels.default_crop; if (g[2] && g[3] && tiff_ifd[i].t_width == imgdata.sizes.raw_width) return g; } return 0; } };
static Raw R; static char info[4096];
extern "C" {
EMSCRIPTEN_KEEPALIVE const char *raw_open(void *buf, size_t n) {
  R.recycle(); int e = R.open_buffer(buf, n); if (!e) e = R.unpack();
  auto &s = R.imgdata.sizes; auto &c = R.imgdata.color; auto &p = R.imgdata.idata;
  if (e) { snprintf(info, sizeof info, "{\"error\":\"%s\"}", libraw_strerror(e)); return info; }
  if (!R.imgdata.rawdata.raw_image) { snprintf(info, sizeof info, "{\"error\":\"This is a processed raw (such as ProRAW). Use a plain Bayer raw file\"}"); return info; }
  int P = p.filters == 9 ? 6 : 2; char cfa[256]; int k = 0;
  for (int y = 0; y < P; y++) for (int x = 0; x < P; x++) { int f = p.filters == 9 ? p.xtrans[y][x] : R.COLOR(y, x); k += snprintf(cfa + k, sizeof cfa - k, "%s%d", k ? "," : "", f == 3 ? 1 : f); }
  char blk[1600]; k = 0; unsigned bw = c.cblack[5], bh = c.cblack[4];
  for (int y = 0; y < P; y++) for (int x = 0; x < P; x++) { int f = p.filters == 9 ? p.xtrans[y][x] : R.COLOR(y, x); unsigned b = c.black + c.cblack[f] + (bw && bh ? c.cblack[6 + (y % bh) * bw + x % bw] : 0); k += snprintf(blk + k, sizeof blk - k, "%s%u", k ? "," : "", b); }
  /* The part meant to be seen, counted from the visible corner. LibRaw counts from the sensor's corner, and skips a DNG's own area when it reaches the edge. */
  auto &q = s.raw_inset_crops[0]; const ushort *g = p.dng_version ? R.area() : 0; int in[4] = {q.cleft - s.left_margin, q.ctop - s.top_margin, q.cwidth, q.cheight};
  if (g) for (int i = 0; i < 4; i++) in[i] = g[i];
  snprintf(info, sizeof info, "{\"make\":\"%s\",\"model\":\"%s\",\"width\":%d,\"height\":%d,\"left\":%d,\"top\":%d,\"pitch\":%d,\"period\":%d,\"cfa\":[%s],\"black\":[%s],\"white\":%u,\"wb\":[%g,%g,%g],\"flip\":%d,\"inset\":[%d,%d,%d,%d],\"iso\":%g,\"shutter\":%.9g,\"aperture\":%g,\"focal\":%g,\"time\":%lld,\"lens\":\"%s\"}",
    p.make, p.model, s.width, s.height, s.left_margin, s.top_margin, s.raw_pitch / 2, P, cfa, blk, c.maximum, c.cam_mul[0], c.cam_mul[1], c.cam_mul[2], s.flip,
    in[0], in[1], in[2], in[3],
    R.imgdata.other.iso_speed, R.imgdata.other.shutter, R.imgdata.other.aperture, R.imgdata.other.focal_len, (long long)R.imgdata.other.timestamp, R.imgdata.lens.Lens);
  return info;
}
EMSCRIPTEN_KEEPALIVE unsigned short *raw_data() { return R.imgdata.rawdata.raw_image; }
// Average whole colour-filter cells into one RGBA half-float pixel each: ready for the GPU, no demosaicing needed.
// Colours come from real sensor values only. m = cells per output pixel along one side.
static inline unsigned short half(float f) {
  union { float f; unsigned u; } v; v.f = f < 6e-5f ? 6e-5f : f; return (unsigned short)((v.u >> 13) - 0x1C000);
}
EMSCRIPTEN_KEEPALIVE unsigned short *raw_shrink(int cx, int cy, int cw, int ch, int maxlong, int *ow, int *oh) {
  auto &p = R.imgdata.idata; auto &c = R.imgdata.color; auto &s = R.imgdata.sizes; int P = p.filters == 9 ? 6 : 2, cell = P == 6 ? 3 : 2;
  int x0 = (cx + cell - 1) / cell * cell, y0 = (cy + cell - 1) / cell * cell, n = 1, L = (cw > ch ? cw : ch); while (L / (cell * n) > maxlong) n++;
  int S = cell * n, w = (cx + cw - x0) / S, h = (cy + ch - y0) / S, pitch = s.raw_pitch / 2; *ow = w; *oh = h;
  unsigned char col[6][6]; float blk[6][6]; unsigned bw = c.cblack[5], bh = c.cblack[4];
  for (int y = 0; y < P; y++) for (int x = 0; x < P; x++) { int f = P == 6 ? p.xtrans[y][x] : R.COLOR(y, x); col[y][x] = f == 3 ? 1 : f; blk[y][x] = c.black + c.cblack[f] + (bw && bh ? c.cblack[6 + (y % bh) * bw + x % bw] : 0); }
  unsigned short *out = (unsigned short *)malloc((size_t)w * h * 8), *o = out; if (!out) return 0; float *acc = (float *)malloc(w * 3 * sizeof(float));
  // the filter pattern repeats, so the gain and black total of each colour depend only on where a cell starts
  int per = P / (S % P ? (P % cell ? P : cell) : P); if (S % P == 0) per = 1; else per = P / cell;
  for (int y = 0; y < h; y++) {
    memset(acc, 0, w * 3 * sizeof(float)); int Y = y0 + y * S;
    for (int j = 0; j < S; j++) { const unsigned short *r = R.imgdata.rawdata.raw_image + (size_t)(Y + j + s.top_margin) * pitch + s.left_margin + x0; const unsigned char *cr = col[(Y + j) % P];
      for (int k = 0; k < S; k++) for (int q = 0; q < per; q++) { int C = cr[(x0 + q * S + k) % P]; float *a = acc + q * 3 + C; const unsigned short *v = r + q * S + k; int st = per * S, sa = per * 3; for (int x = q; x < w; x += per, a += sa, v += st) *a += *v; } }
    float g[2][3], b[2][3]; for (int q = 0; q < per; q++) { float cnt[3] = {0}, bt[3] = {0}; for (int j = 0; j < S; j++) for (int k = 0; k < S; k++) { int yy = (Y + j) % P, xx = (x0 + q * S + k) % P; cnt[col[yy][xx]]++; bt[col[yy][xx]] += blk[yy][xx]; } for (int C = 0; C < 3; C++) { b[q][C] = bt[C]; g[q][C] = 1.f / (cnt[C] * c.maximum - bt[C]); } }
    const float *a = acc; for (int x = 0; x < w; x++, a += 3, o += 4) { int q = per == 1 ? 0 : x & 1; for (int C = 0; C < 3; C++) o[C] = half((a[C] - b[q][C]) * g[q][C]); o[3] = 0x3C00; }
  }
  free(acc); return out;
}
EMSCRIPTEN_KEEPALIVE void raw_close() { R.recycle(); }
}
