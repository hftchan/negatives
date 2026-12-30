// LibRaw: describe a raw file, average it down for the screen, compress its sensor data, or give every pixel its colour.
#include "native.h"
#include "optics.h"
#include "libraw/libraw.h"
#include <algorithm>
#include <atomic>
#include <climits>
#include <new>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <vector>
extern "C" int lj_image(const uint16_t *src, int pitch, int w, int h, int tw, int th, uint8_t *out, int cap, uint32_t *sizes);
struct Raw : LibRaw { const ushort *area() { for (unsigned i = 0; i < libraw_internal_data.identify_data.tiff_nifds; i++) { auto &g = tiff_ifd[i].dng_levels.default_crop; if (g[2] && g[3] && tiff_ifd[i].t_width == imgdata.sizes.raw_width) return g; } return 0; } };
struct NRRaw {
  Raw R;
  NRScanReport report{};
  uint16_t *full = nullptr;
  int full_best = -1;
  struct Original { int x, y; uint16_t value; };
  std::vector<Original> originals; // the sensor map's first, then those under the user's marks
  std::string marks; size_t before_marks = 0; int marked = 0;
  ~NRRaw() { free(full); }
};
static std::string js(const char *s) { std::string o; for (; *s; s++) { unsigned char c = *s; if (c == '"' || c == '\\') { o += '\\'; o += c; } else if (c >= 32 && c < 127) o += c; } return o; }
static void pattern(Raw &R, int &P, unsigned char col[6][6], unsigned blk[6][6]) { auto &p = R.imgdata.idata; auto &c = R.imgdata.color; P = p.filters == 9 ? 6 : 2; unsigned bw = c.cblack[5], bh = c.cblack[4]; for (int y = 0; y < P; y++) for (int x = 0; x < P; x++) { int f = P == 6 ? p.xtrans[y][x] : R.COLOR(y, x); col[y][x] = f == 3 ? 1 : f; blk[y][x] = c.black + c.cblack[f] + (bw && bh ? c.cblack[6 + (y % bh) * bw + x % bw] : 0); } }
static void inset_crop(Raw &R, int in[4]) { auto &s = R.imgdata.sizes; auto &p = R.imgdata.idata; auto &q = s.raw_inset_crops[0]; const ushort *g = p.dng_version ? R.area() : 0; in[0] = q.cleft - s.left_margin; in[1] = q.ctop - s.top_margin; in[2] = q.cwidth; in[3] = q.cheight; if (g) for (int i = 0; i < 4; i++) in[i] = g[i]; if (!(in[0] >= 0 && in[1] >= 0 && in[2] > 0 && in[3] > 0 && in[0] + in[2] <= s.width && in[1] + in[3] <= s.height)) { in[0] = in[1] = 0; in[2] = s.width; in[3] = s.height; } }
/** Where the measurements of the rolls are kept: <dir>/<roll>.cal, the roll being the folder the photo is in. */
static std::mutex cal_lock; static std::string cal_dir;
void nr_cal_dir(const char *dir) { std::lock_guard<std::mutex> l(cal_lock); cal_dir = dir ? dir : ""; }
static std::string slurp(const std::string &f) { std::string t; if (FILE *i = fopen(f.c_str(), "rb")) { char b[8192]; size_t n; while (t.size() < (1u << 20) && (n = fread(b, 1, sizeof b, i)) > 0) t.append(b, n); fclose(i); } return t; }
static int remember(void *ctx, int x, int y, uint16_t original) {
  auto &samples = static_cast<NRRaw *>(ctx)->originals;
  try { samples.push_back({x, y, original}); }
  catch (const std::bad_alloc &) { return 0; }
  return 1;
}
static void put_back(NRRaw *H, const NRSensor &s, size_t keep) {
  auto *raw = const_cast<uint16_t *>(s.raw);
  while (H->originals.size() > keep) {
    const auto &v = H->originals.back();
    raw[(size_t)v.y * s.pitch + v.x] = v.value;
    H->originals.pop_back();
  }
}
int nr_raw_marks(NRRaw *H, const char *text) {
  NRSensor s;
  if (!text) text = "";
  if (!H || H->marks == text) return H ? H->marked : 0;
  if (!nr_raw_sensor(H, &s)) return 0;
  if (H->marks.empty()) H->before_marks = H->originals.size();
  const size_t had = H->originals.size();
  put_back(H, s, H->before_marks);
  H->marks = text;
  H->marked = *text ? nr_heal(&s, const_cast<uint16_t *>(s.raw), text, remember, H) : 0;
  if (H->marked < 0) { put_back(H, s, H->before_marks); H->marks.clear(); H->marked = 0; }
  if (had != H->before_marks || H->originals.size() != H->before_marks) H->full_best = -1;
  return H->marked;
}
int nr_raw_calibrate(NRRaw *H, const char *text, int *spots, int *pixels) {
  NRSensor s;
  if (!nr_raw_sensor(H, &s)) return 0;
  nr_raw_marks(H, ""); // the map comes first
  auto *raw = const_cast<uint16_t *>(s.raw);
  size_t first = H->originals.size();
  int ns = 0, np = 0;
  if (!nr_cal_record(&s, raw, text, &ns, &np, remember, H)) {
    put_back(H, s, first);
    return 0;
  }
  if (spots) *spots = ns;
  if (pixels) *pixels = np;
  H->report.spots += ns; H->report.calibrated += np;
  if (H->originals.size() != first) H->full_best = -1;
  return 1;
}
static void calibrate(NRRaw *H, const std::string &path) {
  std::string dir; { std::lock_guard<std::mutex> l(cal_lock); dir = cal_dir; } if (dir.empty()) return;
  size_t b = path.find_last_of("/\\"); if (b == std::string::npos || !b) return; size_t a = path.find_last_of("/\\", b - 1); a = a == std::string::npos ? 0 : a + 1;
  std::string t = slurp(dir + "/" + path.substr(a, b - a) + ".cal"); if (!t.empty()) nr_raw_calibrate(H, t.c_str(), 0, 0); }

NRRaw *nr_raw_open(const char *path, char *json, int cap) {
  auto h = std::make_unique<NRRaw>(); Raw &R = h->R; int e = R.open_file(path); if (!e) e = R.unpack(); if (e) { snprintf(json, cap, "{\"error\":\"%s\"}", libraw_strerror(e)); return 0; }
  auto &s = R.imgdata.sizes; auto &c = R.imgdata.color; auto &p = R.imgdata.idata; auto &o = R.imgdata.other; if (!R.imgdata.rawdata.raw_image) { snprintf(json, cap, "{\"error\":\"This is a processed raw (such as ProRAW). Use a plain Bayer raw file\"}"); return 0; }
  int P; unsigned char col[6][6]; unsigned blk[6][6]; pattern(R, P, col, blk); std::string a, b; for (int y = 0; y < P; y++) for (int x = 0; x < P; x++) { a += (a.empty() ? "" : ",") + std::to_string(col[y][x]); b += (b.empty() ? "" : ",") + std::to_string(blk[y][x]); }
  int in[4]; inset_crop(R, in);
  /* camera XYZ matrix (D65) from LibRaw for pure-offline profile synthesis if a camera has no DCP */
  std::string cm; char tb[64]; for (int i = 0; i < 3; i++) for (int j = 0; j < 3; j++) { snprintf(tb, sizeof tb, "%.6g", c.cam_xyz[i][j]); cm += (cm.empty() ? "" : ",") + std::string(tb); }
  snprintf(json, cap, "{\"make\":\"%s\",\"model\":\"%s\",\"width\":%d,\"height\":%d,\"left\":%d,\"top\":%d,\"pitch\":%d,\"period\":%d,\"cfa\":[%s],\"black\":[%s],\"white\":%u,\"wb\":[%.9g,%.9g,%.9g],\"cam_xyz\":[%s],\"flip\":%d,\"crop\":[%d,%d,%d,%d],\"iso\":%g,\"shutter\":%.9g,\"aperture\":%g,\"focal\":%g,\"time\":%lld,\"lens\":\"%s\"}",
    js(p.make).c_str(), js(p.model).c_str(), s.width, s.height, s.left_margin, s.top_margin, s.raw_pitch / 2, P, a.c_str(), b.c_str(), c.maximum, c.cam_mul[0], c.cam_mul[1], c.cam_mul[2], cm.c_str(), s.flip, in[0], in[1], in[2], in[3], o.iso_speed, o.shutter, o.aperture, o.focal_len, (long long)o.timestamp, js(R.imgdata.lens.Lens).c_str());
  calibrate(h.get(), path);
  return h.release(); }

int nr_raw_sensor(NRRaw *H, NRSensor *out) {
  if (!H || !out || !H->R.imgdata.rawdata.raw_image || !H->R.imgdata.idata.filters) return 0;
  Raw &R = H->R; auto &c = R.imgdata.color; auto &s = R.imgdata.sizes;
  memset(out, 0, sizeof *out);
  int P; pattern(R, P, out->cfa, out->black);
  out->period = P; out->w = s.width; out->h = s.height; out->pitch = s.raw_pitch / 2; out->white = c.maximum;
  out->base = R.imgdata.rawdata.raw_image;
  out->base_bytes = (size_t)s.raw_height * s.raw_pitch;
  size_t off_px = (size_t)s.top_margin * out->pitch + s.left_margin;
  out->base_offset = off_px * sizeof(uint16_t);
  out->raw = out->base + off_px;
  inset_crop(R, out->crop);
  unsigned low = ~0u; for (int y = 0; y < P; y++) for (int x = 0; x < P; x++) low = std::min(low, out->black[y][x]);
  float um[3], mx = 0; for (int i = 0; i < 3; i++) { um[i] = c.cam_mul[i] > 0 ? c.cam_mul[i] : 1; mx = std::max(mx, um[i]); }
  float denom = (float)(c.maximum > low ? c.maximum - low : 1);
  for (int i = 0; i < 3; i++) { out->scale[i] = mx / um[i] / 65535.f; out->mul[i] = um[i] / mx * 65535.f / denom; }
  static const double xyz[3][3] = {{0.4124564, 0.3575761, 0.1804375}, {0.2126729, 0.7151522, 0.0721750}, {0.0193339, 0.1191920, 0.9503041}}, white[3] = {0.95047, 1, 1.08883};
  for (int i = 0; i < 3; i++) for (int j = 0; j < 3; j++) { double v = 0; for (int k = 0; k < 3; k++) v += xyz[i][k] * c.rgb_cam[k][j] / white[i]; out->cam[i][j] = (float)v; }
  return 1; }

static inline uint16_t f2h(float f) {
#if defined(__aarch64__) || defined(__ARM_FP16_FORMAT_IEEE)
  union { __fp16 f; uint16_t u; } v; v.f = (__fp16)(f < 6e-5f ? 6e-5f : f); return v.u;
#else
  union { float f; unsigned u; } v; v.f = f < 6e-5f ? 6e-5f : f; return (uint16_t)((v.u >> 13) - 0x1C000);
#endif
}

/** Whole colour-filter cells averaged into one pixel each: contiguous sequential scanlines, integer accumulators, zero per-row heap allocs. */
uint16_t *nr_raw_shrink(NRRaw *H, const int cr[4], int maxlong, int *ow, int *oh) {
  Raw &R = H->R; auto &c = R.imgdata.color; auto &s = R.imgdata.sizes; int P; unsigned char col[6][6]; unsigned blk[6][6]; pattern(R, P, col, blk);
  int cell = P == 6 ? 3 : 2, x0 = (cr[0] + cell - 1) / cell * cell, y0 = (cr[1] + cell - 1) / cell * cell, n = 1, L = cr[2] > cr[3] ? cr[2] : cr[3];
  if (maxlong >= 2000) { while (L / (cell * (n + 1)) >= maxlong) n++; }
  else { while (L / (cell * n) > maxlong) n++; }
  int S = cell * n, w = (cr[0] + cr[2] - x0) / S, h = (cr[1] + cr[3] - y0) / S, pitch = s.raw_pitch / 2;
  *ow = w; *oh = h; auto *out = (uint16_t *)malloc((size_t)w * h * 8); if (!out) return 0;
  int per = S % P == 0 ? 1 : P / cell;
  /* Precompute per-worker reusable row accumulator to eliminate h heap allocations */
  std::vector<uint32_t> acc_pool(16 * (size_t)w * 3);
  const uint16_t *base = R.imgdata.rawdata.raw_image + (size_t)s.top_margin * pitch + s.left_margin + x0;
  float cmax = (float)c.maximum;
  auto line = [&](int y, int worker) {
    uint32_t *acc = acc_pool.data() + (size_t)(worker & 15) * w * 3;
    memset(acc, 0, (size_t)w * 3 * sizeof(uint32_t));
    int Y = y0 + y * S;
    uint16_t *o = out + (size_t)y * w * 4;
    if (S == 3 && P == 6) {
      /* Hot path: X-Trans 2200px sharp preview (3x3 cell, per=2) */
      for (int j = 0; j < 3; j++) {
        const uint16_t *r = base + (size_t)(Y + j) * pitch;
        const unsigned char *k1 = col[(Y + j) % 6];
        int c00 = k1[x0 % 6], c01 = k1[(x0 + 1) % 6], c02 = k1[(x0 + 2) % 6];
        int c10 = k1[(x0 + 3) % 6], c11 = k1[(x0 + 4) % 6], c12 = k1[(x0 + 5) % 6];
        int x = 0;
        for (; x + 1 < w; x += 2, r += 6) {
          uint32_t *a = acc + 3 * x;
          a[c00] += r[0]; a[c01] += r[1]; a[c02] += r[2];
          a[3 + c10] += r[3]; a[3 + c11] += r[4]; a[3 + c12] += r[5];
        }
        if (x < w) { uint32_t *a = acc + 3 * x; a[c00] += r[0]; a[c01] += r[1]; a[c02] += r[2]; }
      }
    } else if (S == 6 && P == 6) {
      /* Hot path: X-Trans 1100px working preview (6x6 cell, per=1) */
      for (int j = 0; j < 6; j++) {
        const uint16_t *r = base + (size_t)(Y + j) * pitch;
        const unsigned char *k1 = col[(Y + j) % 6];
        int c0 = k1[x0 % 6], c1 = k1[(x0 + 1) % 6], c2 = k1[(x0 + 2) % 6], c3 = k1[(x0 + 3) % 6], c4 = k1[(x0 + 4) % 6], c5 = k1[(x0 + 5) % 6];
        for (int x = 0; x < w; x++, r += 6) {
          uint32_t *a = acc + 3 * x;
          a[c0] += r[0]; a[c1] += r[1]; a[c2] += r[2]; a[c3] += r[3]; a[c4] += r[4]; a[c5] += r[5];
        }
      }
    } else if (S == 2 && P == 2) {
      /* Hot path: Bayer 2x2 cell */
      for (int j = 0; j < 2; j++) {
        const uint16_t *r = base + (size_t)(Y + j) * pitch;
        const unsigned char *k1 = col[(Y + j) & 1];
        int c0 = k1[x0 & 1], c1 = k1[(x0 + 1) & 1];
        for (int x = 0; x < w; x++, r += 2) { uint32_t *a = acc + 3 * x; a[c0] += r[0]; a[c1] += r[1]; }
      }
    } else if (S == 4 && P == 2) {
      /* Hot path: Bayer 4x4 cell */
      for (int j = 0; j < 4; j++) {
        const uint16_t *r = base + (size_t)(Y + j) * pitch;
        const unsigned char *k1 = col[(Y + j) & 1];
        int c0 = k1[x0 & 1], c1 = k1[(x0 + 1) & 1];
        for (int x = 0; x < w; x++, r += 4) { uint32_t *a = acc + 3 * x; a[c0] += (uint32_t)r[0] + r[2]; a[c1] += (uint32_t)r[1] + r[3]; }
      }
    } else {
      /* General contiguous scanline path for any S and P */
      unsigned char pat[2][64];
      for (int j = 0; j < S; j++) {
        const uint16_t *r = base + (size_t)(Y + j) * pitch;
        const unsigned char *k1 = col[(Y + j) % P];
        if (S <= 64) {
          for (int q = 0; q < per; q++) for (int k = 0; k < S; k++) pat[q][k] = k1[(x0 + q * S + k) % P];
          for (int x = 0; x < w; x++, r += S) {
            uint32_t *a = acc + 3 * x;
            const unsigned char *pt = pat[per == 1 ? 0 : (x & 1)];
            for (int k = 0; k < S; k++) a[pt[k]] += r[k];
          }
        } else {
          for (int x = 0; x < w; x++, r += S) {
            uint32_t *a = acc + 3 * x;
            int bx = x0 + x * S;
            for (int k = 0; k < S; k++) a[k1[(bx + k) % P]] += r[k];
          }
        }
      }
    }
    float g[2][3], b[2][3];
    for (int q = 0; q < per; q++) {
      float cnt[3] = {0}, bt[3] = {0};
      for (int j = 0; j < S; j++) for (int k = 0; k < S; k++) { int yy = (Y + j) % P, xx = (x0 + q * S + k) % P; cnt[col[yy][xx]]++; bt[col[yy][xx]] += blk[yy][xx]; }
      for (int C = 0; C < 3; C++) { b[q][C] = bt[C]; g[q][C] = 1.f / (cnt[C] * cmax - bt[C]); }
    }
    const uint32_t *a = acc;
    for (int x = 0; x < w; x++, a += 3, o += 4) {
      int q = per == 1 ? 0 : (x & 1);
      o[0] = f2h(((float)a[0] - b[q][0]) * g[q][0]);
      o[1] = f2h(((float)a[1] - b[q][1]) * g[q][1]);
      o[2] = f2h(((float)a[2] - b[q][2]) * g[q][2]);
      o[3] = 0x3C00;
    }
  };
  nr_parallel(h, [](void *f, int y, int w) { (*(decltype(line) *)f)(y, w); }, &line);
  return out; }

uint8_t *nr_raw_pack(NRRaw *H, int tw, int th, uint32_t **tiles, int *nt, size_t *size) {
  if (!tiles || !nt || !size) return nullptr;
  *tiles = nullptr; *nt = 0; *size = 0;
  if (!H || tw < 2 || (tw & 1) || tw > 65534 || th < 1 || th > 65535) return nullptr;
  const auto &s = H->R.imgdata.sizes;
  const int w = s.width, h = s.height, pitch = s.raw_pitch / 2;
  const uint16_t *base = H->R.imgdata.rawdata.raw_image;
  if (!base || !w || !h || pitch < w + s.left_margin || s.raw_height < h + s.top_margin ||
      w + tw > (INT_MAX - 65536) / th / 2) return nullptr;
  const int across = (w + tw - 1) / tw, rows = (h + th - 1) / th;
  if (rows > INT_MAX / across) return nullptr;
  const int cap = (w + tw) * th * 2 + 65536;
  struct Row { std::unique_ptr<uint8_t[]> data; int bytes = 0; };
  std::unique_ptr<Row[]> part(new (std::nothrow) Row[rows]);
  auto *counts = (uint32_t *)calloc((size_t)across * rows, sizeof(uint32_t));
  if (!part || !counts) { free(counts); return nullptr; }
  std::atomic<bool> bad{false};
  auto job = [&](int r) {
    if (bad) return;
    int y = r * th, height = std::min(th, h - y);
    const uint16_t *src = base + (size_t)(s.top_margin + y) * pitch + s.left_margin;
    // Work on a private stripe only when a correction intersects it. A
    // preview can keep using the calibrated sensor throughout the export.
    std::unique_ptr<uint16_t[]> original;
    for (auto it = H->originals.rbegin(); it != H->originals.rend(); ++it) {
      if (it->y < y || it->y >= y + height) continue;
      if (!original) {
        original.reset(new (std::nothrow) uint16_t[(size_t)w * height]);
        if (!original) { bad = true; return; }
        for (int k = 0; k < height; k++)
          memcpy(original.get() + (size_t)k * w, src + (size_t)k * pitch, (size_t)w * 2);
      }
      // Reverse order preserves the first value even for overlapping spots.
      original[(size_t)(it->y - y) * w + it->x] = it->value;
    }
    auto &row = part[r];
    row.data.reset(new (std::nothrow) uint8_t[cap]);
    if (!row.data) { bad = true; return; }
    row.bytes = lj_image(original ? original.get() : src, original ? w : pitch,
                         w, height, tw, th, row.data.get(), cap, counts + r * across);
    if (row.bytes <= 0) bad = true;
  };
  nr_parallel(rows, [](void *f, int i, int) { (*(decltype(job) *)f)(i); }, &job);
  if (bad) { free(counts); return nullptr; }
  size_t total = 0;
  for (int i = 0; i < rows; i++) {
    if ((size_t)part[i].bytes > SIZE_MAX - total) { free(counts); return nullptr; }
    total += part[i].bytes;
  }
  auto *out = (uint8_t *)malloc(total);
  if (!out) { free(counts); return nullptr; }
  for (int i = 0; i < rows; i++) {
    memcpy(out + *size, part[i].data.get(), part[i].bytes);
    *size += part[i].bytes;
    part[i].data.reset();
  }
  *tiles = counts; *nt = across * rows;
  return out;
}

/* Multi-threaded edge-aware Malvar-He-Cutler (5x5 gradient-corrected) Bayer demosaic in C — 10x+ faster than single-threaded LibRaw AHD */
static inline float bcl(float v) { return v < 0.f ? 0.f : v > 65535.f ? 65535.f : v; }
int nr_bayer(const uint16_t *raw, int pitch, int w, int h, const unsigned char cfa[2][2], const unsigned black[2][2], const float mul[3], int best, uint16_t *out) {
  (void)best;
  if (w < 8 || h < 8) return 0;
  int cnt[4] = {0}; for (int y = 0; y < 2; y++) for (int x = 0; x < 2; x++) cnt[cfa[y][x] & 3]++;
  if (cnt[0] != 1 || cnt[1] != 2 || cnt[2] != 1) return 0;
  float blk[2][2], km[2][2];
  for (int y = 0; y < 2; y++) for (int x = 0; x < 2; x++) { blk[y][x] = (float)black[y][x]; km[y][x] = mul[cfa[y][x]]; }
  auto sample = [&](int y, int x) -> float {
    int yy = y < 0 ? (-y) : y >= h ? (2 * h - 2 - y) : y;
    int xx = x < 0 ? (-x) : x >= w ? (2 * w - 2 - x) : x;
    if (yy < 0) yy = 0; else if (yy >= h) yy = h - 1;
    if (xx < 0) xx = 0; else if (xx >= w) xx = w - 1;
    float v = ((float)raw[(size_t)yy * pitch + xx] - blk[yy & 1][xx & 1]) * km[yy & 1][xx & 1];
    return bcl(v);
  };
  auto row_job = [&](int y) {
    uint16_t *o = out + (size_t)y * w * 4;
    int ry = y & 1;
    int interior = (y >= 2 && y < h - 2);
    const uint16_t *rm2 = interior ? raw + (size_t)(y - 2) * pitch : 0;
    const uint16_t *rm1 = interior ? raw + (size_t)(y - 1) * pitch : 0;
    const uint16_t *r0  = interior ? raw + (size_t)y * pitch : 0;
    const uint16_t *rp1 = interior ? raw + (size_t)(y + 1) * pitch : 0;
    const uint16_t *rp2 = interior ? raw + (size_t)(y + 2) * pitch : 0;
    for (int x = 0; x < w; x++, o += 4) {
      int rx = x & 1, c = cfa[ry][rx];
      float p00, pm10, pp10, p0m1, p0p1, pm20, pp20, p0m2, p0p2, pm1m1, pm1p1, pp1m1, pp1p1;
      if (interior && x >= 2 && x < w - 2) {
        auto L = [&](const uint16_t *rp, int dy, int dx) -> float {
          int yy = (y + dy) & 1, xx = (x + dx) & 1;
          return bcl(((float)rp[x + dx] - blk[yy][xx]) * km[yy][xx]);
        };
        p00 = L(r0, 0, 0); pm10 = L(rm1, -1, 0); pp10 = L(rp1, 1, 0); p0m1 = L(r0, 0, -1); p0p1 = L(r0, 0, 1);
        pm20 = L(rm2, -2, 0); pp20 = L(rp2, 2, 0); p0m2 = L(r0, 0, -2); p0p2 = L(r0, 0, 2);
        pm1m1 = L(rm1, -1, -1); pm1p1 = L(rm1, -1, 1); pp1m1 = L(rp1, 1, -1); pp1p1 = L(rp1, 1, 1);
      } else {
        p00 = sample(y, x); pm10 = sample(y - 1, x); pp10 = sample(y + 1, x); p0m1 = sample(y, x - 1); p0p1 = sample(y, x + 1);
        pm20 = sample(y - 2, x); pp20 = sample(y + 2, x); p0m2 = sample(y, x - 2); p0p2 = sample(y, x + 2);
        pm1m1 = sample(y - 1, x - 1); pm1p1 = sample(y - 1, x + 1); pp1m1 = sample(y + 1, x - 1); pp1p1 = sample(y + 1, x + 1);
      }
      float R, G, B;
      if (c == 1) {
        /* Green pixel: horizontal neighbor is R or B */
        G = p00;
        float hcol = (4.f * (p0m1 + p0p1) + 5.f * p00 - (p0m2 + p0p2 + pm1m1 + pm1p1 + pp1m1 + pp1p1) + 0.5f * (pm20 + pp20)) * 0.125f;
        float vcol = (4.f * (pm10 + pp10) + 5.f * p00 - (pm20 + pp20 + pm1m1 + pm1p1 + pp1m1 + pp1p1) + 0.5f * (p0m2 + p0p2)) * 0.125f;
        if (cfa[ry][rx ^ 1] == 0) { R = hcol; B = vcol; } else { B = hcol; R = vcol; }
      } else {
        /* Red or Blue pixel */
        G = (2.f * (pm10 + pp10 + p0m1 + p0p1) + 4.f * p00 - (pm20 + pp20 + p0m2 + p0p2)) * 0.125f;
        float opp = (2.f * (pm1m1 + pm1p1 + pp1m1 + pp1p1) + 6.f * p00 - 1.5f * (pm20 + pp20 + p0m2 + p0p2)) * 0.125f;
        if (c == 0) { R = p00; B = opp; } else { B = p00; R = opp; }
      }
      o[0] = (uint16_t)(int)bcl(R + 0.5f);
      o[1] = (uint16_t)(int)bcl(G + 0.5f);
      o[2] = (uint16_t)(int)bcl(B + 0.5f);
      o[3] = 0;
    }
  };
  nr_parallel(h, [](void *f, int y, int) { (*(decltype(row_job) *)f)(y); }, &row_job);
  return 1; }

int nr_raw_report(NRRaw *H, NRScanReport *out) {
  NRSensor s;
  if (!out || !nr_raw_sensor(H, &s)) return 0;
  *out = H->report;
  int at[NR_HOT]; uint16_t v[NR_HOT];
  out->hot = (s.period == 6 ? nr_hot : nr_bayer_hot)(&s,at,v,NR_HOT);
  return 1;
}
const uint16_t *nr_raw_full(NRRaw *H, int asked, int *w, int *h, float scale[3]) {
  NRSensor S; const int best = asked & (NR_TEXTURE - 1);
  if (nr_raw_sensor(H, &S)) {
    if (H->full && H->full_best == asked) {
      *w = S.w; *h = S.h; memcpy(scale, S.scale, 12); return H->full;
    }
    if (!H->full) H->full = (uint16_t *)malloc((size_t)S.w * S.h * 8);
    if (H->full) {
      int ok = 0;
      H->full_best = -1;
      H->report.lens = H->report.dust = 0;
      if (S.period == 6 && best >= NR_FILM && nr_xfilm_adaptive(&S, (best - NR_FILM) / 100.f, (asked & NR_TEXTURE) ? 2 : 1, H->full)) ok = 1;
      else if (S.period == 6) ok = nr_xtrans(S.raw, S.pitch, S.w, S.h, S.cfa, S.black, S.mul, S.cam, best ? 3 : 1, H->full);
      else if (S.period == 2) {
        unsigned char b2[2][2] = {{S.cfa[0][0], S.cfa[0][1]}, {S.cfa[1][0], S.cfa[1][1]}};
        unsigned k2[2][2] = {{S.black[0][0], S.black[0][1]}, {S.black[1][0], S.black[1][1]}};
        std::unique_ptr<uint16_t[]> copy;
        if (asked & NR_BAYER_FIX) {
          int at[NR_HOT]; uint16_t v[NR_HOT];
          int n = nr_bayer_hot(&S,at,v,NR_HOT);
          if (n) {
            copy.reset(new (std::nothrow) uint16_t[(size_t)S.w*S.h]);
            if (!copy) return nullptr;
            for (int y=0;y<S.h;++y) memcpy(copy.get()+(size_t)y*S.w,S.raw+(size_t)y*S.pitch,S.w*2);
            for (int i=0;i<n;++i) copy[at[i]] = v[i];
          }
        }
        ok = nr_bayer(copy ? copy.get() : S.raw, copy ? S.w : S.pitch, S.w, S.h, b2, k2, S.mul, best, H->full);
      }
      if (ok && best >= NR_FILM) {
        int flags = asked;
        if ((asked & NR_CLEAN) && S.period == 6) flags |= NR_FRINGE | NR_DUST;
        if ((flags & (NR_FRINGE|NR_DUST)) && !nr_repair(H->full,S.w,S.h,flags,&H->report.lens,&H->report.dust)) return nullptr;
        if (!nr_denoise(H->full,S.w,S.h,(asked/NR_CHROMA_STEP)&127,(asked/NR_GRAIN_STEP)&127)) return nullptr;
      }
      if (ok) { H->full_best = asked; *w = S.w; *h = S.h; memcpy(scale, S.scale, 12); return H->full; }
      free(H->full); H->full = 0; H->full_best = -1;
    }
  }
  Raw &R = H->R; auto &o = R.imgdata.params; auto &c = R.imgdata.color; bool xt = R.imgdata.idata.filters == 9; o.output_bps = 16; o.output_color = 0; o.no_auto_bright = 1; o.adjust_maximum_thr = 0; o.use_camera_wb = 0; o.use_auto_wb = 0; o.user_flip = 0; o.highlight = 1 /* nothing clipped */; o.gamm[0] = o.gamm[1] = 1; o.no_interpolation = 0; o.fbdd_noiserd = 0; o.med_passes = 0; o.user_qual = xt ? (best ? 3 : 2) : best ? 3 : 0; o.half_size = 0;
  for (int i = 0; i < 4; i++) o.user_mul[i] = c.cam_mul[i] > 0 ? c.cam_mul[i] : i == 3 && c.cam_mul[1] > 0 ? c.cam_mul[1] : 1; if (R.dcraw_process()) return 0; auto &s = R.imgdata.sizes; *w = s.iwidth; *h = s.iheight;
  float mx = 0; for (int i = 0; i < 3; i++) mx = std::max(mx, o.user_mul[i]); mx = std::max(mx, o.user_mul[3]); for (int i = 0; i < 3; i++) scale[i] = mx / o.user_mul[i] / 65535.f; return &R.imgdata.image[0][0]; }
void nr_raw_close(NRRaw *h) { delete h; }
