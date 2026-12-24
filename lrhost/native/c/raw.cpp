// LibRaw: describe a raw file, average it down for the screen, compress its sensor data, or give every pixel its colour.
#include "native.h"
#include "libraw/libraw.h"
#include <atomic>
#include <memory>
#include <string>
#include <vector>
extern "C" int lj_image(const uint16_t *src, int pitch, int w, int h, int tw, int th, uint8_t *out, int cap, uint32_t *sizes);
struct Raw : LibRaw { const ushort *area() { for (unsigned i = 0; i < libraw_internal_data.identify_data.tiff_nifds; i++) { auto &g = tiff_ifd[i].dng_levels.default_crop; if (g[2] && g[3] && tiff_ifd[i].t_width == imgdata.sizes.raw_width) return g; } return 0; } };
struct NRRaw { Raw R; uint16_t *full = 0; ~NRRaw() { free(full); } };
static std::string js(const char *s) { std::string o; for (; *s; s++) { unsigned char c = *s; if (c == '"' || c == '\\') { o += '\\'; o += c; } else if (c >= 32 && c < 127) o += c; } return o; }
static void pattern(Raw &R, int &P, unsigned char col[6][6], unsigned blk[6][6]) { auto &p = R.imgdata.idata; auto &c = R.imgdata.color; P = p.filters == 9 ? 6 : 2; unsigned bw = c.cblack[5], bh = c.cblack[4]; for (int y = 0; y < P; y++) for (int x = 0; x < P; x++) { int f = P == 6 ? p.xtrans[y][x] : R.COLOR(y, x); col[y][x] = f == 3 ? 1 : f; blk[y][x] = c.black + c.cblack[f] + (bw && bh ? c.cblack[6 + (y % bh) * bw + x % bw] : 0); } }
NRRaw *nr_raw_open(const char *path, char *json, int cap) {
  auto h = std::make_unique<NRRaw>(); Raw &R = h->R; int e = R.open_file(path); if (!e) e = R.unpack(); if (e) { snprintf(json, cap, "{\"error\":\"%s\"}", libraw_strerror(e)); return 0; }
  auto &s = R.imgdata.sizes; auto &c = R.imgdata.color; auto &p = R.imgdata.idata; auto &o = R.imgdata.other; if (!R.imgdata.rawdata.raw_image) { snprintf(json, cap, "{\"error\":\"This is a processed raw (such as ProRAW). Use a plain Bayer raw file\"}"); return 0; }
  int P; unsigned char col[6][6]; unsigned blk[6][6]; pattern(R, P, col, blk); std::string a, b; for (int y = 0; y < P; y++) for (int x = 0; x < P; x++) { a += (a.empty() ? "" : ",") + std::to_string(col[y][x]); b += (b.empty() ? "" : ",") + std::to_string(blk[y][x]); }
  /* the part meant to be seen, counted from the visible corner; a DNG says it itself */
  auto &q = s.raw_inset_crops[0]; const ushort *g = p.dng_version ? R.area() : 0; int in[4] = {q.cleft - s.left_margin, q.ctop - s.top_margin, q.cwidth, q.cheight}; if (g) for (int i = 0; i < 4; i++) in[i] = g[i];
  if (!(in[0] >= 0 && in[1] >= 0 && in[2] > 0 && in[3] > 0 && in[0] + in[2] <= s.width && in[1] + in[3] <= s.height)) { in[0] = in[1] = 0; in[2] = s.width; in[3] = s.height; }
  snprintf(json, cap, "{\"make\":\"%s\",\"model\":\"%s\",\"width\":%d,\"height\":%d,\"left\":%d,\"top\":%d,\"pitch\":%d,\"period\":%d,\"cfa\":[%s],\"black\":[%s],\"white\":%u,\"wb\":[%.9g,%.9g,%.9g],\"flip\":%d,\"crop\":[%d,%d,%d,%d],\"iso\":%g,\"shutter\":%.9g,\"aperture\":%g,\"focal\":%g,\"time\":%lld,\"lens\":\"%s\"}",
    js(p.make).c_str(), js(p.model).c_str(), s.width, s.height, s.left_margin, s.top_margin, s.raw_pitch / 2, P, a.c_str(), b.c_str(), c.maximum, c.cam_mul[0], c.cam_mul[1], c.cam_mul[2], s.flip, in[0], in[1], in[2], in[3], o.iso_speed, o.shutter, o.aperture, o.focal_len, (long long)o.timestamp, js(R.imgdata.lens.Lens).c_str());
  return h.release(); }
static inline uint16_t half(float f) { union { float f; unsigned u; } v; v.f = f < 6e-5f ? 6e-5f : f; return (uint16_t)((v.u >> 13) - 0x1C000); }
/** Whole colour-filter cells averaged into one pixel each: every colour comes from real sensor values */
uint16_t *nr_raw_shrink(NRRaw *H, const int cr[4], int maxlong, int *ow, int *oh) {
  Raw &R = H->R; auto &c = R.imgdata.color; auto &s = R.imgdata.sizes; int P; unsigned char col[6][6]; unsigned blk[6][6]; pattern(R, P, col, blk); int cell = P == 6 ? 3 : 2, x0 = (cr[0] + cell - 1) / cell * cell, y0 = (cr[1] + cell - 1) / cell * cell, n = 1, L = cr[2] > cr[3] ? cr[2] : cr[3]; while (L / (cell * n) > maxlong) n++;
  int S = cell * n, w = (cr[0] + cr[2] - x0) / S, h = (cr[1] + cr[3] - y0) / S, pitch = s.raw_pitch / 2; *ow = w; *oh = h; auto *out = (uint16_t *)malloc((size_t)w * h * 8); if (!out) return 0; int per = S % P == 0 ? 1 : P / cell;
  auto line = [&](int y) { std::vector<float> acc(w * 3, 0.f); int Y = y0 + y * S; uint16_t *o = out + (size_t)y * w * 4;
    for (int j = 0; j < S; j++) { const uint16_t *r = R.imgdata.rawdata.raw_image + (size_t)(Y + j + s.top_margin) * pitch + s.left_margin + x0; const unsigned char *k1 = col[(Y + j) % P]; for (int k = 0; k < S; k++) for (int q = 0; q < per; q++) { int C = k1[(x0 + q * S + k) % P]; float *a = acc.data() + q * 3 + C; const uint16_t *v = r + q * S + k; int st = per * S, sa = per * 3; for (int x = q; x < w; x += per, a += sa, v += st) *a += *v; } }
    float g[2][3], b[2][3]; for (int q = 0; q < per; q++) { float cnt[3] = {0}, bt[3] = {0}; for (int j = 0; j < S; j++) for (int k = 0; k < S; k++) { int yy = (Y + j) % P, xx = (x0 + q * S + k) % P; cnt[col[yy][xx]]++; bt[col[yy][xx]] += blk[yy][xx]; } for (int C = 0; C < 3; C++) { b[q][C] = bt[C]; g[q][C] = 1.f / (cnt[C] * c.maximum - bt[C]); } }
    const float *a = acc.data(); for (int x = 0; x < w; x++, a += 3, o += 4) { int q = per == 1 ? 0 : x & 1; for (int C = 0; C < 3; C++) o[C] = half((a[C] - b[q][C]) * g[q][C]); o[3] = 0x3C00; } };
  nr_parallel(h, [](void *f, int y, int) { (*(decltype(line) *)f)(y); }, &line); return out; }
uint8_t *nr_raw_pack(NRRaw *H, int tw, int th, uint32_t **tiles, int *nt, size_t *size) {
  Raw &R = H->R; auto &s = R.imgdata.sizes; int across = (s.width + tw - 1) / tw, rows = (s.height + th - 1) / th, pitch = s.raw_pitch / 2, cap = (s.width + tw) * th * 2 + 65536; std::vector<std::vector<uint8_t>> part(rows); *nt = across * rows; auto *t = *tiles = (uint32_t *)calloc(*nt, 4); std::atomic<bool> bad{false};
  auto job = [&](int r) { std::unique_ptr<uint8_t[]> b(new (std::nothrow) uint8_t[cap]); if (!b) { bad = true; return; } int y = r * th, z = lj_image(R.imgdata.rawdata.raw_image + (size_t)(s.top_margin + y) * pitch + s.left_margin, pitch, s.width, std::min(th, s.height - y), tw, th, b.get(), cap, t + r * across); if (z <= 0) bad = true; else part[r].assign(b.get(), b.get() + z); };
  nr_parallel(rows, [](void *f, int i, int) { (*(decltype(job) *)f)(i); }, &job); size_t n = 0; for (auto &p : part) n += p.size(); auto *o = bad ? 0 : (uint8_t *)malloc(n); if (!o) { free(t); *tiles = 0; return 0; } *size = 0; for (auto &p : part) { memcpy(o + *size, p.data(), p.size()); *size += p.size(); } return o; }
const uint16_t *nr_raw_full(NRRaw *H, int best, int *w, int *h, float scale[3]) {
  if (H->R.imgdata.idata.filters == 9) { Raw &R = H->R; auto &c = R.imgdata.color; auto &s = R.imgdata.sizes; int P; unsigned char col[6][6]; unsigned blk[6][6]; pattern(R, P, col, blk); unsigned low = ~0u; for (auto &r : blk) for (unsigned v : r) low = std::min(low, v);
    float um[3], mx = 0, mul[3], cam[3][3]; for (int i = 0; i < 3; i++) { um[i] = c.cam_mul[i] > 0 ? c.cam_mul[i] : 1; mx = std::max(mx, um[i]); } for (int i = 0; i < 3; i++) { scale[i] = mx / um[i] / 65535.f; mul[i] = um[i] / mx * 65535.f / (c.maximum - low); }
    static const double xyz[3][3] = {{0.4124564, 0.3575761, 0.1804375}, {0.2126729, 0.7151522, 0.0721750}, {0.0193339, 0.1191920, 0.9503041}}, white[3] = {0.95047, 1, 1.08883}; for (int i = 0; i < 3; i++) for (int j = 0; j < 3; j++) { double v = 0; for (int k = 0; k < 3; k++) v += xyz[i][k] * c.rgb_cam[k][j] / white[i]; cam[i][j] = (float)v; }
    if (!H->full) H->full = (uint16_t *)malloc((size_t)s.width * s.height * 8); if (H->full && nr_xtrans(R.imgdata.rawdata.raw_image + (size_t)s.top_margin * (s.raw_pitch / 2) + s.left_margin, s.raw_pitch / 2, s.width, s.height, col, blk, mul, cam, best ? 3 : 1, H->full)) { *w = s.width; *h = s.height; return H->full; } free(H->full); H->full = 0; }
  Raw &R = H->R; auto &o = R.imgdata.params; auto &c = R.imgdata.color; bool xt = R.imgdata.idata.filters == 9; o.output_bps = 16; o.output_color = 0; o.no_auto_bright = 1; o.adjust_maximum_thr = 0; o.use_camera_wb = 0; o.use_auto_wb = 0; o.user_flip = 0; o.highlight = 1 /* nothing clipped */; o.gamm[0] = o.gamm[1] = 1; o.no_interpolation = 0; o.fbdd_noiserd = 0; o.med_passes = 0; o.user_qual = xt ? (best ? 3 : 2) : best ? 3 : 0; o.half_size = 0;
  for (int i = 0; i < 4; i++) o.user_mul[i] = c.cam_mul[i] > 0 ? c.cam_mul[i] : i == 3 && c.cam_mul[1] > 0 ? c.cam_mul[1] : 1; if (R.dcraw_process()) return 0; auto &s = R.imgdata.sizes; *w = s.iwidth; *h = s.iheight;
  float mx = 0; for (int i = 0; i < 3; i++) mx = std::max(mx, o.user_mul[i]); mx = std::max(mx, o.user_mul[3]); for (int i = 0; i < 3; i++) scale[i] = mx / o.user_mul[i] / 65535.f; return &R.imgdata.image[0][0]; }
void nr_raw_close(NRRaw *h) { delete h; }
