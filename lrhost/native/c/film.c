// Film Lab 2.3 negative conversion and print controls.
#pragma GCC diagnostic ignored "-Wmissing-braces"
#include <stddef.h>
#include "film.h"
#include "film_data.h"
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
_Static_assert(offsetof(NFPhoto, legacy) == (NF_VALUES - 1) * 4, "nf_load and nf_save walk the sliders as one row");

#define TAU .12f
#define HEAD 1.25f                                            // room above the film edge, so bare light does not clip into the picture
#define D_LOW -.0969100130f                                   // -log10(HEAD)
#define D_HIGH 3.1f
#define OPAQUE 2.45f                                          // denser than any negative: the film holder
#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif
static const float LUMA[3] = {.2126f, .7152f, .0722f};
static inline float cl(float x, float a, float b) { return !(x >= a) ? a : x > b ? b : x; }
static int up(const void *a, const void *b) { float x = *(const float *)a, y = *(const float *)b; return (x > y) - (x < y); }
static float pct(float *v, int n, float q) { if (n < 1) return 0; qsort(v, (size_t)n, sizeof *v, up); float p = q * (n - 1); int i = (int)p; return i + 1 < n ? v[i] + (v[i + 1] - v[i]) * (p - i) : v[n - 1]; }

/* ---- the clear edge of the film ---- */
static int strip(const float *prof, int n, float level, int *s, int *e) {
  int lim = (int)(n * .22f), i = 0; while (i < lim && prof[i] <= level * .8f) i++;
  if (i >= lim) return 0;
  *s = i; while (i < lim && prof[i] > level * .8f) i++;
  *e = i; return i < lim;
}
int nf_edge(const uint16_t *im, int w, int h, NFEdge *out) {
  memset(out, 0, sizeof *out); out->rect[2] = out->rect[3] = 1; if (w < 32 || h < 32) return 0;
  int L = w > h ? w : h, W = L > 1040 ? (int)((int64_t)w * 1040 / L) : w, H = L > 1040 ? (int)((int64_t)h * 1040 / L) : h;
  float *a = malloc(sizeof(float) * 3 * W * H), *g = malloc(sizeof(float) * W * H), *t = malloc(sizeof(float) * (W > H ? W : H) * (size_t)8), *line = malloc(sizeof(float) * (W + H) * 4), *prof = malloc(sizeof(float) * (W + H));
  if (!a || !g || !t || !line || !prof) { free(a); free(g); free(t); free(line); free(prof); return 0; }
  nr_cut(im, w, h, 0, 0, w, h, W, H, a);
  for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) { float s = 0; int n = 0; for (int j = -1; j <= 1; j++) for (int i = -1; i <= 1; i++) { int X = x + i, Y = y + j; if (X < 0 || Y < 0 || X >= W || Y >= H) continue; s += a[3 * (Y * W + X) + 1]; n++; } g[y * W + x] = s / n; }
  int step = W * H / 40000 + 1, m = 0; float *smp = malloc(sizeof(float) * (W * H / step + 1)); if (!smp) { free(a); free(g); free(t); free(line); free(prof); return 0; }
  for (int i = 0; i < W * H; i += step) smp[m++] = g[i];
  float lev = pct(smp, m, .993f); out->top = lev; int S[4], E[4], found = 0;
  { double q[3] = {0}; int k = 0; for (int i = 0; i < W * H; i++) if (g[i] >= lev * .97f) { for (int c = 0; c < 3; c++) q[c] += a[3 * i + c]; k++; } for (int c = 0; c < 3; c++) out->bright[c] = k ? (float)(q[c] / k) : 0; }
  for (int side = 0; side < 4; side++) {
    int across = side < 2 ? W : H, deep = side < 2 ? H : W, a0 = (int)(across * .2f), a1 = (int)(across * .8f), k12 = (int)(deep * .12f);
    for (int d = 0; d < deep; d++) { int n = 0; for (int q = a0; q < a1; q++) { int x = side < 2 ? q : side == 2 ? d : W - 1 - d, y = side < 2 ? (side == 0 ? d : H - 1 - d) : q; line[n++] = g[y * W + x]; } prof[d] = pct(line, n, .6f); }
    float mx = 0; for (int d = 0; d < k12; d++) mx = fmaxf(mx, prof[d]);
    float level = lev; if (mx > lev * .45f) { memcpy(line, prof, sizeof(float) * k12); level = pct(line, k12, .98f); }
    if (!strip(prof, deep, level, &S[side], &E[side])) { int k = 0, lim = (int)(deep * .2f); while (k < lim && prof[k] < lev * .006f) k++; S[side] = -1; E[side] = k + (int)(deep * (k ? .02f : .035f)); continue; }
    int s = S[side] + 3, e = E[side] - 3; if (e <= s) { s = S[side] + 1; e = E[side]; } if (e <= s) continue;
    for (int c = 0; c < 3; c++) { int n = 0, lim = (W + H) * 4, st = ((a1 - a0) * (e - s)) / lim + 1, k = 0; for (int d = s; d < e; d++) for (int q = a0; q < a1; q++, k++) { if (k % st) continue; int x = side < 2 ? q : side == 2 ? d : W - 1 - d, y = side < 2 ? (side == 0 ? d : H - 1 - d) : q; if (n < lim) line[n++] = a[3 * (y * W + x) + c]; } out->side[side][c] = pct(line, n, .5f); }
    out->has[side] = out->side[side][1] > 1e-5f && out->side[side][0] > 1e-5f && out->side[side][2] > 1e-5f; found += out->has[side];
  }
  out->rect[0] = (float)E[2] / W; out->rect[2] = 1 - (float)E[3] / W; out->rect[1] = (float)E[0] / H; out->rect[3] = 1 - (float)E[1] / H;
  out->sides = found; for (int c = 0; c < 3; c++) { float v[4]; int n = 0; for (int s = 0; s < 4; s++) if (out->has[s]) v[n++] = out->side[s][c]; out->rim[c] = n ? pct(v, n, .5f) : 0; }
  free(a); free(g); free(t); free(line); free(prof); free(smp); return found;
}
static void tone2(const float *v, float *r) { r[0] = log10f(v[0] / v[1]); r[1] = log10f(v[2] / v[1]); }
#define EDGE_NEAR 15
int nf_roll_edge(NFEdge *e, int n) {
  float *a = malloc(sizeof(float) * (n * 4 + 4) * 3), *b, *r; if (!a) return 0; b = a + n * 4 + 4; r = b + n * 4 + 4; int m = 0, own = 0;
  for (int i = 0; i < n; i++) { float best = 9, q[2]; int k = -1; for (int s = 0; s < 4; s++) if (e[i].has[s]) { tone2(e[i].side[s], q); if (q[1] - q[0] < best) { best = q[1] - q[0]; k = s; } } if (k >= 0) { tone2(e[i].side[k], q); a[m] = q[0]; b[m++] = q[1]; } }
  if (!m) { free(a); return 0; }
  float ca, cb; { float *u = malloc(sizeof(float) * m); if (!u) { free(a); return 0; } memcpy(u, a, sizeof(float) * m); ca = pct(u, m, .5f); memcpy(u, b, sizeof(float) * m); cb = pct(u, m, .5f); free(u); }
  float *lv = r; int nl = 0; char *ok = calloc((size_t)n, 1); if (!ok) { free(a); return 0; } m = 0;
  for (int i = 0; i < n; i++) { float q[2], top = 0; int k = -1, c = 0; for (int s = 0; s < 4; s++) if (e[i].has[s]) { tone2(e[i].side[s], q); if (fabsf(q[0] - ca) < .03f && fabsf(q[1] - cb) < .05f) { c++; if (e[i].side[s][1] > top) { top = e[i].side[s][1]; k = s; } } }
    if (k >= 0) { tone2(e[i].side[k], q); a[i] = q[0]; b[i] = q[1]; e[i].rim[1] = top; e[i].sides = c; ok[i] = (char)c; own++; lv[nl++] = top; } }
  float g = nl ? pct(lv, nl, .5f) : 0; if (g > 0) for (int i = 0; i < n; i++) { float v[2][EDGE_NEAR]; int k = 0, near = 0; float lev[4]; for (int d = 0; d < n && k < EDGE_NEAR; d++) for (int z = d ? -1 : 1; z < 2 && k < EDGE_NEAR; z += 2) { int j = i + z * d; if (j < 0 || j >= n || !ok[j]) continue; v[0][k] = a[j]; v[1][k++] = b[j]; }
    float x = pct(v[0], k, .5f), y = pct(v[1], k, .5f), t = e[i].rim[1];
    if (!ok[i]) {
      for (int need = 2; need && !near; need--) for (int z = -1; z < 2; z += 2) for (int j = i + z, c = 0; j >= 0 && j < n && c < 2; j += z) if (ok[j] && ok[j] >= need) { lev[near++] = e[j].rim[1]; c++; }
      t = near ? pct(lev, near, .5f) : g; const float *q = e[i].bright; if (e[i].top > t && q[0] > 0 && q[2] > 0) { float z[2]; tone2(q, z); if (fabsf(z[0] - ca) < .05f && fabsf(z[1] - cb) < .08f) t = e[i].top; } e[i].sides = 0; }
    e[i].rim[0] = t * powf(10, x); e[i].rim[1] = t; e[i].rim[2] = t * powf(10, y); }
  free(ok); free(a); return own;
}

/* ---- learning from the roll ---- */
void nf_grid(const uint16_t *im, int w, int h, const float r[4], const float rim[3], float *out) {
  float dx = (r[2] - r[0]) * .03f, dy = (r[3] - r[1]) * .035f; int x0 = (int)((r[0] + dx) * w), x1 = (int)((r[2] - dx) * w), y0 = (int)((r[1] + dy) * h), y1 = (int)((r[3] - dy) * h);
  if (x0 < 0) x0 = 0; if (y0 < 0) y0 = 0; if (x1 > w) x1 = w; if (y1 > h) y1 = h; if (x1 <= x0) { x0 = 0; x1 = w; } if (y1 <= y0) { y0 = 0; y1 = h; }
  nr_cut(im, w, h, x0, y0, x1 - x0, y1 - y0, NF_GRID_W, NF_GRID_H, out);
  for (int i = 0; i < 3 * NF_GRID; i++) out[i] = -log10f(fmaxf(out[i] / fmaxf(rim[i % 3], 1e-9f), 1e-4f));
}
static int solve3(double A[3][4]) { for (int i = 0; i < 3; i++) { int p = i; for (int j = i + 1; j < 3; j++) if (fabs(A[j][i]) > fabs(A[p][i])) p = j; if (fabs(A[p][i]) < 1e-12) return 0; if (p != i) for (int k = 0; k < 4; k++) { double t = A[i][k]; A[i][k] = A[p][k]; A[p][k] = t; } for (int j = 0; j < 3; j++) if (j != i) { double f = A[j][i] / A[i][i]; for (int k = i; k < 4; k++) A[j][k] -= f * A[i][k]; } } for (int i = 0; i < 3; i++) A[i][3] /= A[i][i]; return 1; }
static inline float sat1(float x) { return 1 - expf(-(x > 0 ? x : 0) / TAU); }
static inline float bend(const float *t, float x, float light) { float s = sat1(x); return (t[0] + light) * s + t[1] * x + t[2] * x * x; }
static int varied(const float *g, float *tmp) { float m[3]; for (int c = 0; c < 3; c++) { for (int i = 0; i < NF_GRID; i++) tmp[i] = g[3 * i + c]; m[c] = pct(tmp, NF_GRID, .5f); } int n = 0; for (int i = 0; i < NF_GRID; i++) n += fabsf(g[3 * i] - m[0]) < .035f && fabsf(g[3 * i + 1] - m[1]) < .035f && fabsf(g[3 * i + 2] - m[2]) < .035f; return n < .7f * NF_GRID; }

/* Estimate chroma from the 90th percentile residual of red and blue
   against green, the green density span and the green versus red slope. */
static float frame_chroma(const float *g, float *span_out, float *bR_out) {
  double sx = 0, sy[2] = {0}, sxx = 0, sxy[2] = {0}, srr = 0; int n = 0;
  float vg[NF_GRID], res[NF_GRID];
  for (int i = 0; i < NF_GRID; i++) {
    float yg = g[3 * i + 1], xr = g[3 * i], xb = g[3 * i + 2];
    if (yg <= .02f || yg >= 2.25f) continue;
    vg[n] = yg; sx += yg; sxx += (double)yg * yg;
    sy[0] += xr; sxy[0] += (double)yg * xr; srr += (double)xr * xr;
    sy[1] += xb; sxy[1] += (double)yg * xb;
    n++;
  }
  if (span_out) *span_out = n >= 30 ? pct(vg, n, .95f) - pct(vg, n, .05f) : 0;
  if (bR_out) *bR_out = 1.f;
  if (n < 30) return -1;
  double mx = sx / n, vx = sxx / n - mx * mx;
  if (vx < 5e-5) return -1;
  if (bR_out) {
    double mr = sy[0] / n, vr = srr / n - mr * mr;
    if (vr > 5e-5) *bR_out = (float)((sxy[0] / n - mx * mr) / vr);
  }
  float best = 0;
  for (int c = 0; c < 2; c++) {
    double my = sy[c] / n, b = (sxy[c] / n - mx * my) / vx, a = my - b * mx;
    int k = 0;
    for (int i = 0; i < NF_GRID; i++) {
      float yg = g[3 * i + 1]; if (yg <= .02f || yg >= 2.25f) continue;
      res[k++] = fabsf(g[3 * i + 2 * c] - (float)(a + b * yg));
    }
    float r90 = pct(res, k, .9f);
    if (r90 > best) best = r90;
  }
  return best;
}

static void classify_roll_stats(const float *G, int n, int *is_bw_out, float *bR_med_out) {
  float *cr = malloc(sizeof(float) * (size_t)(n + 1)), *br = malloc(sizeof(float) * (size_t)(n + 1));
  *is_bw_out = 0; *bR_med_out = 1.f;
  if (!cr || !br) { free(cr); free(br); return; }
  int m = 0, good_span = 0;
  for (int i = 0; i < n; i++) {
    float sp = 0, bR = 1.f, c = frame_chroma(G + (size_t)i * 3 * NF_GRID, &sp, &bR);
    if (c >= 0 && sp > .08f) {
      cr[m] = c; br[m] = bR; m++;
      if (sp > .12f) good_span++;
    }
  }
  if (m >= 1) *bR_med_out = pct(br, m, .5f);
  if (m >= 2) {
    *is_bw_out = pct(cr, m, .5f) < .014f;
  } else if (m == 1 && good_span >= 1) {
    // Slightly tighter threshold in single-frame mode (max real B&W = 0.0112, min real color = 0.0172)
    *is_bw_out = cr[0] < .0135f;
  }
  free(cr); free(br);
}

/* centre: the average light of the photos goes into the film curve. Right for a whole album; wrong for a few photos, which may all have been taken under street lamps */
static void line_reg(const float *G, const int *idx, int n, const float *prior, const double lam[3], int centre, float *axis, float *light) {
  static const double U[2] = {.563, -.826}, ALONG = .025, ACROSS = .20;
  size_t N = (size_t)n * NF_GRID; memcpy(axis, prior, sizeof(float) * 6); memset(light, 0, sizeof(float) * 2 * n); if (!n) return;
  float *w = malloc(sizeof(float) * N * 4), *mem = malloc(sizeof(float) * n * 4); if (!w || !mem) { free(w); free(mem); return; }
  float *q = w + N, *S = w + 2 * N, *mass = mem, *tmp = mem + n, *mid = mem + 2 * n; double med = 0, th[2][3], sig = .2; for (int c = 0; c < 6; c++) th[c / 3][c % 3] = prior[c];
  for (int k = 0; k < n; k++) { const float *g = G + (size_t)idx[k] * 3 * NF_GRID; float *b = w + (size_t)k * NF_GRID, *s = S + (size_t)k * 2 * NF_GRID; double a = 0; for (int i = 0; i < NF_GRID; i++) { b[i] = bend(prior + 3, g[3 * i + 2], 0) - bend(prior, g[3 * i], 0); a += b[i]; s[2 * i] = sat1(g[3 * i]); s[2 * i + 1] = sat1(g[3 * i + 2]); } med += a / NF_GRID / n; }
  for (size_t i = 0; i < N; i++) w[i] = G[(size_t)idx[i / NF_GRID] * 3 * NF_GRID + i % NF_GRID * 3 + 1] > OPAQUE ? 0 : expf(-fmaxf(w[i] - (float)med, 0) / .1f) / NF_GRID;
  double P00 = ALONG * U[0] * U[0] + ACROSS * U[1] * U[1], P01 = (ALONG - ACROSS) * U[0] * U[1], P11 = ALONG * U[1] * U[1] + ACROSS * U[0] * U[0];
  for (int it = 0; it < 30; it++) {
    for (int k = 0; k < n; k++) { const float *g = G + (size_t)idx[k] * 3 * NF_GRID, *s = S + (size_t)k * 2 * NF_GRID, *b = w + (size_t)k * NF_GRID; float *o = q + (size_t)k * NF_GRID; double h0 = P00, h1 = P11, b0 = 0, b1 = 0, m = 0;
      for (int i = 0; i < NF_GRID; i++) { double x = g[3 * i], y = g[3 * i + 1], z = g[3 * i + 2], r = y - th[0][0] * s[2 * i] - th[0][1] * x - th[0][2] * x * x, t = y - th[1][0] * s[2 * i + 1] - th[1][1] * z - th[1][2] * z * z, e = r - light[2 * k] * s[2 * i], f = t - light[2 * k + 1] * s[2 * i + 1], v = 1 + .5 * (e * e + f * f) / (sig * sig), a = b[i] / (v * sqrt(v));
        o[i] = (float)a; m += a; h0 += a * s[2 * i] * s[2 * i]; h1 += a * s[2 * i + 1] * s[2 * i + 1]; b0 += a * s[2 * i] * r; b1 += a * s[2 * i + 1] * t; }
      double det = h0 * h1 - P01 * P01; light[2 * k] = (float)((h1 * b0 - P01 * b1) / det); light[2 * k + 1] = (float)((h0 * b1 - P01 * b0) / det); mass[k] = (float)m; }
    if (centre) for (int c = 0; c < 2; c++) { for (int k = 0; k < n; k++) mid[k] = light[2 * k + c]; float m = pct(mid, n, .5f); if (n >= 5) { int cut = n / 5; m = 0; for (int k = cut; k < n - cut; k++) m += mid[k]; m /= n - 2 * cut; } for (int k = 0; k < n; k++) light[2 * k + c] -= .5f * m; }
    memcpy(tmp, mass, sizeof(float) * n); double mm = pct(tmp, n, .5f), tot = 1e-9, A[2][3][4] = {{{0}}};
    for (int k = 0; k < n; k++) { const float *g = G + (size_t)idx[k] * 3 * NF_GRID, *s = S + (size_t)k * 2 * NF_GRID, *o = q + (size_t)k * NF_GRID; double cap = fmin(1, mm / fmax(mass[k], 1e-9)); tot += cap * mass[k];
      for (int i = 0; i < NF_GRID; i++) { double a = cap * o[i]; if (a <= 0) continue; for (int c = 0; c < 2; c++) { double x = g[3 * i + 2 * c], B[3] = {s[2 * i + c], x, x * x}, y = g[3 * i + 1] - light[2 * k + c] * s[2 * i + c]; for (int u = 0; u < 3; u++) { for (int v = 0; v < 3; v++) A[c][u][v] += a * B[u] * B[v]; A[c][u][3] += a * B[u] * y; } } } }
    int ok = 1; for (int c = 0; c < 2; c++) { for (int u = 0; u < 3; u++) { for (int v = 0; v < 4; v++) A[c][u][v] /= tot; A[c][u][u] += lam[u]; A[c][u][3] += lam[u] * prior[3 * c + u]; } if (!solve3(A[c])) { ok = 0; break; } for (int u = 0; u < 3; u++) th[c][u] = A[c][u][3]; }
    if (!ok) break; sig = fmax(.03, sig * .88); }
  for (int c = 0; c < 6; c++) axis[c] = (float)th[c / 3][c % 3];
  free(w); free(mem);
}
static void line(const float *G, const int *idx, int n, const float *prior, float *axis, float *light) {
  static const double lam[3] = {.08, .02, .05};
  line_reg(G, idx, n, prior, lam, 1, axis, light);
}
static float apart(const float *a, const float *b) { float s = 0; for (int k = 1; k <= 3; k++) for (int c = 0; c < 2; c++) s += fabsf(bend(a + 3 * c, .3f * k, 0) - bend(b + 3 * c, .3f * k, 0)); return s / 6; }
#define FEW 6
static void few(const float *G, const int *idx, int n, const NDFew *F, const float *known, float *axis, float *light) {
  enum { M = 6 + 2 * FEW }; float p[6]; double Pi[6][6] = {{0}}, th[M], sig = .2, med = 0; const double K = 50000. / NF_GRID;
  for (int i = 0; i < 6; i++) { p[i] = known ? known[i] : (float)F->mean[i]; for (int j = 0; j < 6; j++) Pi[i][j] = known ? (i == j) / (.01 * .01) : F->sure[6 * i + j]; }
  float (*blue)[NF_GRID] = malloc(sizeof(float) * NF_GRID * n); memcpy(axis, p, sizeof p); memset(light, 0, sizeof(float) * 2 * n); if (!blue) return;
  for (int k = 0; k < n; k++) { const float *g = G + (size_t)idx[k] * 3 * NF_GRID; for (int i = 0; i < NF_GRID; i++) { blue[k][i] = bend(p + 3, g[3 * i + 2], 0) - bend(p, g[3 * i], 0); med += blue[k][i] / NF_GRID / n; } }
  for (int i = 0; i < M; i++) th[i] = i < 6 ? p[i] : 0;
  int N = 6 + 2 * n; for (int it = 0; it < 30; it++) { double A[M][M + 1]; memset(A, 0, sizeof A); for (int i = 0; i < 6; i++) for (int j = 0; j < 6; j++) { A[i][j] = Pi[i][j]; A[i][N] += Pi[i][j] * p[j]; }
    for (int k = 0; k < n; k++) { const float *g = G + (size_t)idx[k] * 3 * NF_GRID; for (int i = 0; i < NF_GRID; i++) { if (g[3 * i + 1] > OPAQUE) continue; double B[2][4], e[2], y = g[3 * i + 1], q = 0; for (int c = 0; c < 2; c++) { double x = g[3 * i + 2 * c]; B[c][0] = B[c][3] = sat1((float)x); B[c][1] = x; B[c][2] = x * x; e[c] = y - th[3 * c] * B[c][0] - th[3 * c + 1] * x - th[3 * c + 2] * x * x - th[6 + 2 * k + c] * B[c][3]; q += e[c] * e[c]; }
        q = 1 + .5 * q / (sig * sig); q = K * exp(-fmax(blue[k][i] - med, 0) / .1) / (q * sqrt(q));
        for (int c = 0; c < 2; c++) { int at[4] = {3 * c, 3 * c + 1, 3 * c + 2, 6 + 2 * k + c}; for (int u = 0; u < 4; u++) { for (int v = 0; v < 4; v++) A[at[u]][at[v]] += q * B[c][u] * B[c][v]; A[at[u]][N] += q * B[c][u] * y; } } }
      for (int u = 0; u < 2; u++) for (int v = 0; v < 2; v++) A[6 + 2 * k + u][6 + 2 * k + v] += F->light[2 * u + v]; }
    for (int i = 0; i < N; i++) { double f = A[i][i]; if (!(f > 1e-9)) { free(blue); return; } for (int j = i; j <= N; j++) A[i][j] /= f; for (int k = 0; k < N; k++) if (k != i && (f = A[k][i]) != 0) for (int j = i; j <= N; j++) A[k][j] -= f * A[i][j]; }
    for (int i = 0; i < N; i++) th[i] = A[i][N]; sig = fmax(.03, sig * .88); }
  for (int i = 0; i < 6; i++) axis[i] = (float)th[i]; for (int i = 0; i < 2 * n; i++) light[i] = (float)th[6 + i]; free(blue);
}
void nf_roll(const float *G, const unsigned char *use, int n, NFRoll *R, float *light) { nf_roll_known(G, use, n, NULL, R, light); }
void nf_roll_known(const float *G, const unsigned char *use, int n, const NFPhoto *known, NFRoll *R, float *light) {
  int cam = R->model / 3 % 2, *idx = malloc(sizeof(int) * (n + 1)), m = 0; float tmp[NF_GRID], *lt = calloc((size_t)n * 2 + 2, sizeof(float)); R->rejected = 0; memset(light, 0, sizeof(float) * 2 * n); if (!idx || !lt) { free(idx); free(lt); memcpy(R->axis, ND_MODEL[cam][0].axis, sizeof R->axis); return; }
  for (int i = 0; i < n; i++) { if (use && !use[i]) continue; if (varied(G + (size_t)i * 3 * NF_GRID, tmp)) idx[m++] = i; else R->rejected++; }
  R->frames = m; int fam = 0; if (m < 1) { memcpy(R->axis, known ? known->axis : ND_MODEL[cam][0].axis, sizeof R->axis); if (known) fam = known->model % 3; }
  else if (m <= FEW) { few(G, idx, m, &ND_FEW[cam], known ? known->axis : NULL, R->axis, lt); if (known) fam = known->model % 3; for (int i = 0; i < m; i++) { light[2 * idx[i]] = lt[2 * i]; light[2 * idx[i] + 1] = lt[2 * i + 1]; } }
  else { line(G, idx, m, ND_MODEL[cam][0].axis, R->axis, lt); float k = apart(R->axis, ND_MODEL[cam][1].axis), f = apart(R->axis, ND_MODEL[cam][2].axis); if (m >= 4) fam = k < .6f * f ? 1 : f < .6f * k ? 2 : 0; if (fam) line(G, idx, m, ND_MODEL[cam][fam].axis, R->axis, lt);
    float t = m >= 8 ? 1 : m / 8.f; const float *p = ND_MODEL[cam][fam].axis; for (int i = 0; i < 6; i++) R->axis[i] = p[i] + t * (R->axis[i] - p[i]); for (int i = 0; i < m; i++) { light[2 * idx[i]] = lt[2 * i]; light[2 * idx[i] + 1] = lt[2 * i + 1]; } }
  R->model = cam * 3 + fam; free(idx); free(lt);
}

/* ---- one photo (Film Lab 2: True H&D inversion, black point compensation, calibrated sliders) ---- */
static inline float table(const NDModel *m, float x) {
  const float *X = m->x, *Y = m->y;
  if (x <= X[1]) return Y[1] * expf(fmaxf((x - X[1]) * 28.f, -20.f));
  if (x >= X[ND_TAB - 1]) return Y[ND_TAB - 1] * expf(fminf((x - X[ND_TAB - 1]) * 5.2f, 8.f));
  int a = 1, b = ND_TAB - 1; while (b - a > 1) { int c = (a + b) / 2; if (X[c] <= x) a = c; else b = c; }
  float t = (x - X[a]) / (X[b] - X[a]); return expf(logf(Y[a]) + t * (logf(Y[b]) - logf(Y[a])));
}
static float inv_table(const NDModel *m, float E) {
  const float *X = m->x, *Y = m->y;
  if (E <= 1e-7f) return X[1] - 20.f / 28.f;
  if (E <= Y[1]) return X[1] + logf(E / Y[1]) / 28.f;
  if (E >= Y[ND_TAB - 1]) return X[ND_TAB - 1] + logf(E / Y[ND_TAB - 1]) / 5.2f;
  int a = 1, b = ND_TAB - 1; while (b - a > 1) { int c = (a + b) / 2; if (Y[c] <= E) a = c; else b = c; }
  float t = (logf(E) - logf(Y[a])) / (logf(Y[b]) - logf(Y[a])); return X[a] + t * (X[b] - X[a]);
}
static inline float d_to_ev(const NDModel *M, int bw, float d) {
  if (bw) return d / .20f;
  return log2f(fmaxf(table(M, d), 1e-7f));
}
static inline float ev_to_d(const NDModel *M, int bw, float ev) {
  if (bw) return ev * .20f;
  return inv_table(M, exp2f(cl(ev, -14.f, 14.f)));
}

static void feat(const float *X, float m, float *f) { float x = (X[0] - m) / .2f, y = (X[2] - m) / .2f, a = (m - .6f) / .5f, k = .2f * 9 / fmaxf(hypotf(x, y) * .2f, 1.8f); x *= k > 1 ? 1 : k; y *= k > 1 ? 1 : k;
  f[0] = x; f[1] = y; f[2] = x * a; f[3] = y * a; f[4] = x * a * a; f[5] = y * a * a; f[6] = x * x; f[7] = y * y; f[8] = x * y; f[9] = x * x * a; f[10] = y * y * a; f[11] = x * y * a; f[12] = x * x * x; f[13] = y * y * y; f[14] = x * x * y; f[15] = x * y * y; }
/* Engine 3. Film records dark things on its flat "toe", where a big difference in light leaves only a small difference in density. Reading colour
   straight from density therefore washed dark colours out and turned dark reds brown. So: first the light each layer saw, then the colour.
   shift: a change of light per layer (warmth, tint). Returns how much brighter this is than the average density says */
#define FOG .006f
#define PRINT 1.65f                                             // contrast of the print. At 1.45 (engine 2) a white wall came out light grey
#define KEEP 1.3f                                               // how much darker a strong yellow or orange prints instead of turning white
#define EACH .18f                                               // curve per channel, for warm colours only
#define LIFT .28f                                               // stops brighter in daylight
#define HALF .75f                                               // how much of the light's colour is taken out unless the slider says otherwise
#define GRAIN .03f                                              // density below which colour is mostly grain
#define LIGHT 4.9f                                              // density to light (natural log) on the straight part of the film
static float deep(const NDModel *M, const float *X, const float *shift, float I, float *f) {
  float E[3], m = 0; for (int c = 0; c < 3; c++) { E[c] = logf(table(M, X[c]) + FOG) + shift[c]; m += E[c] / 3; }
  float x = E[0] - m, y = E[2] - m, k = 1 / sqrtf(1 + (x * x + y * y) / (2.2f * 2.2f)), a = cl((m + 1) / 3, -1.6f, 1.2f); x *= k; y *= k;
  // close to clear film there is more grain than colour: believe the colour only as far as it stands out from that
  float i = fmaxf(I, 0), sure = i * i / (i * i + GRAIN * GRAIN); x *= sure; y *= sure;
  f[0] = x; f[1] = y; f[2] = x * x; f[3] = y * y; f[4] = x * y; f[5] = x * x * x; f[6] = y * y * y; f[7] = x * x * y; f[8] = x * y * y; f[9] = x * a; f[10] = y * a; f[11] = x * a * a; f[12] = y * a * a; f[13] = x * x * a; f[14] = y * y * a; f[15] = x * y * a;
  return expf(m) / (table(M, I) + FOG);
}
static void straight(const NFPhoto *p, const float *d, float *X) { float s = p->lightAmount; X[0] = bend(p->axis, d[0], p->light[0] * s); X[1] = d[1]; X[2] = bend(p->axis + 3, d[2], p->light[1] * s); }
void nf_grey(NFPhoto *p, const float d[3]) {
  for (int c = 0; c < 2; c++) p->light[c] = cl((d[1] - bend(p->axis + 3 * c, d[2 * c], 0)) / fmaxf(sat1(d[2 * c]), .05f), -.6f, .6f); p->lightAmount = 1; p->warmth = p->tint = 0; }
static const NDModel *model(const NFPhoto *p) { int m = p->model < 0 || p->model > 5 ? 0 : p->model; return &ND_MODEL[m / 3][m % 3]; }

/* Film Lab 2: Adaptive Print Exposure & Darkroom Multigrade Contrast in true scene-EV space */
#ifndef HARD
#define HARD 1.85f                                              // black and white: how far past the usual paper contrast an automatic print may go
#define NIGHT .6f                                               // black and white: how much darker (stops) a photo that is mostly shadow stays
#define OPEN .9f                                                // black and white: the middle of the picture is never much further than this (stops) under middle grey
#endif
void nf_expose(const float *g, NFPhoto *p) {
  const NDModel *M = model(p);
  float v[NF_GRID]; int n = 0;
  for (int i = 0; i < NF_GRID; i++) {
    if (g[3 * i + 1] > OPAQUE) continue;
    float I;
    if (p->bw) I = .3f * g[3 * i] + .6f * g[3 * i + 1] + .1f * g[3 * i + 2];
    else { float X[3]; straight(p, g + 3 * i, X); I = (X[0] + X[1] + X[2]) / 3; }
    v[n++] = d_to_ev(M, p->bw, I);
  }
  if (!n) { p->pivot = .55f; p->range = 1; return; }
  float ev_base = d_to_ev(M, p->bw, 0.f);
  float lo = pct(v, n, .015f), md = pct(v, n, .50f), hi = pct(v, n, .990f), hi995 = pct(v, n, .995f);
  float lo_c = fmaxf(lo, ev_base - .15f);
  float span = fmaxf(hi - lo_c, p->bw ? .5f : 1.8f);
  // Black and white: a thin or flat negative goes on harder paper, up to about grade 5, as a printer would do. An empty frame has nothing to stretch
  float f = p->bw ? cl(5.8f / span, .70f, 1.35f + HARD * cl((hi - lo_c - .35f) / .35f, 0.f, 1.f)) : cl(5.7f / span, .88f, 1.15f), hard = p->bw ? fmaxf(f / 1.35f, 1.f) : 1.f;
  float ev_piv = .5f * (lo_c + hi);
  // Highlight headroom guard for small intense light sources / skylights
  if (hi995 - ev_piv > 3.20f / f) ev_piv = fmaxf(ev_piv, hi995 - 3.35f / f);
  // Opaque film holders can dominate the densest percentiles. Limit their
  // influence before the separate low-key adjustment.
  ev_piv = fminf(ev_piv, md + 1.5f / hard);
  // Low-key / night preservation (keeps night skies & moody interiors dark while gently lifting normal daylight midtones)
  float skew = (md - lo_c) / span;
  float lk = cl((.38f - skew) / .16f, 0.f, 1.f);
  float near_base = cl((ev_base + 1.5f - lo_c) / 1.2f, 0.f, 1.f);
  float dark_scene = lk * near_base;
  ev_piv += (p->bw ? NIGHT / hard : 1.05f) * dark_scene;
  // Black and white: the middle of the picture stays readable even when most of the film is nearly clear; the brightest parts give way a little
  if (p->bw) { float m = f * (md - ev_piv), least = -(OPEN + .6f * dark_scene); if (m < least) ev_piv -= .85f * (least - m) / f; }
  // Daylight prints a little brighter, so that whites are white
  if (!p->bw) ev_piv -= LIFT * (1.f - dark_scene);

  p->range = f;
  p->pivot = cl(ev_to_d(M, p->bw, ev_piv), .01f, 2.2f);
}

static float soft(float x, float n) { static const float A = .82f / .18f; x = x > 0 ? x : 0; float q = powf(x, n), k = powf(.18f, n) * A; return q / (q + k); }
static inline float bpc_toe(float y, float alpha, float s_knee) {
  return y > 0 ? y * (1.f - alpha * expf(-y / s_knee)) : 0.f;
}
static void gamut(float *o) { float Y = fmaxf(o[0] * LUMA[0] + o[1] * LUMA[1] + o[2] * LUMA[2], 1e-6f), m = fminf(o[0], fminf(o[1], o[2])); if (m < 0) { float f = Y / fmaxf(Y - m, 1e-6f); for (int c = 0; c < 3; c++) o[c] = Y + (o[c] - Y) * f; } }
/* How far a colour reaches towards the edge of what a screen can show: its brightest channel, without the corner a plain maximum has
   where red and green change places. At that corner red and green are nearly the brightness itself, so the channels BELOW it count a
   little too; otherwise blue drops sharply along one line of pale yellows, which no table can follow and an eye can see. Never less than
   the plain maximum */
#ifndef REACH
#define REACH .3f
#endif
static float brightest(const float *o, float Y) { float s = 0; for (int c = 0; c < 3; c++) { float d = o[c] - Y; if (d < 0) d *= -REACH; d *= d; s += d * d; } return Y + sqrtf(sqrtf(s)); }
/* Smooth hue-preserving highlight shoulder above hi_roll: prevents harsh single-channel 255 clipping on bright yellow petals & skylights while leaving o <= hi_roll untouched */
static void highlight_roll(float *o, float hi_roll) {
  float mx = brightest(o, o[0] * LUMA[0] + o[1] * LUMA[1] + o[2] * LUMA[2]);
  if (mx <= hi_roll) return;
  // Map luminance and peak through the same smooth shoulder. Switching
  // from desaturation to RGB scaling at a threshold creates a discontinuity
  // that shows up as false colour even in a dense export LUT.
  float Y = cl(o[0] * LUMA[0] + o[1] * LUMA[1] + o[2] * LUMA[2], 0.f, mx);
  float span = .995f - hi_roll;
  float peak = hi_roll + span * tanhf((mx - hi_roll) / span);
  float grey = Y <= hi_roll ? Y : hi_roll + span * tanhf((Y - hi_roll) / span);
  float t = cl((peak - grey) / fmaxf(mx - Y, 1e-6f), 0.f, 1.f);
  for (int c = 0; c < 3; c++) o[c] = grey + (o[c] - Y) * t;
}
static float bump(float h, float c, float w) { float d = fabsf(h - c); if (d > (float)M_PI) d = 2 * (float)M_PI - d; d /= w; return d >= 1 ? 0 : (1 - d * d) * (1 - d * d); }

/* One-time runtime cache of paper Dmax black point and Dmin white point computed directly
   from ND_PAPER[0..1] in film_data.h (no third-party spectral constants stored in public source,
   and zero redundant expf() calls per voxel during nf_bake()). */
static float PAPER_BP[2][3];
static float PAPER_YBP[2];
static float PAPER_YWP[2];
static atomic_int PAPER_STATE = 0; /* 0=uninit, 1=initing, 2=ready */

static void paper_eval_neutral(const NDPaper *q, float h_neut, float out[3]) {
  float g0 = cl((h_neut + 1.3f) / 2.6f * (ND_H - 1), 0, ND_H - 2.001f);
  int gi = (int)g0; g0 -= gi;
  float D[3];
  for (int c = 0; c < 3; c++) {
    float H = q->cal[gi][c] + (q->cal[gi + 1][c] - q->cal[gi][c]) * g0;
    if (H < -.55f) H = -.55f - .45f * tanhf((-H - .55f) / .45f);
    float x = cl((H + 2.2f) / 4.4f * (ND_C - 1), 0, ND_C - 1.001f);
    int i = (int)x;
    D[c] = q->cur[i][c] + (q->cur[i + 1][c] - q->cur[i][c]) * (x - i);
  }
  out[0] = out[1] = out[2] = 0.f;
  for (int i = 0; i < ND_WL; i++) {
    float T = expf(-2.302585093f * (q->dye[i][0] * D[0] + q->dye[i][1] * D[1] + q->dye[i][2] * D[2]));
    for (int c = 0; c < 3; c++) out[c] += T * q->rgb[i][c];
  }
  for (int c = 0; c < 3; c++) out[c] /= q->white;
}

static void paper_init_bounds(void) {
  if (atomic_load_explicit(&PAPER_STATE, memory_order_acquire) == 2) return;
  int expected = 0;
  if (atomic_compare_exchange_strong_explicit(&PAPER_STATE, &expected, 1, memory_order_acq_rel, memory_order_acquire)) {
    for (int k = 0; k < 2; k++) {
      float wp[3];
      paper_eval_neutral(&ND_PAPER[k], 1.15f, PAPER_BP[k]);
      paper_eval_neutral(&ND_PAPER[k], -1.25f, wp);
      PAPER_YBP[k] = fmaxf(PAPER_BP[k][0] * LUMA[0] + PAPER_BP[k][1] * LUMA[1] + PAPER_BP[k][2] * LUMA[2], 1e-6f);
      PAPER_YWP[k] = fmaxf(wp[0] * LUMA[0] + wp[1] * LUMA[1] + wp[2] * LUMA[2], PAPER_YBP[k] + 0.1f);
    }
    atomic_store_explicit(&PAPER_STATE, 2, memory_order_release);
  } else {
    while (atomic_load_explicit(&PAPER_STATE, memory_order_acquire) != 2) {}
  }
}

static void natural(const NFPhoto *p, float *o) {
  float sat = cl(p->saturation, -1.f, 2.f), skv = cl(p->skies, -2.f, 2.f), stv = cl(p->stone, -2.f, 2.f), lfv = cl(p->leaves, -2.f, 2.f);
  if (sat == 0 && skv == 0 && stv == 0 && lfv == 0) return;
  float r = fmaxf(o[0], 0), g = fmaxf(o[1], 0), b = fmaxf(o[2], 0), l = cbrtf(.4122214708f * r + .5363325363f * g + .0514459929f * b), m = cbrtf(.2119034982f * r + .6806995451f * g + .1073969566f * b), s = cbrtf(.0883024619f * r + .2817188376f * g + .6299787005f * b);
  float L = .2104542553f * l + .7936177850f * m - .0040720468f * s, a = 1.9779984951f * l - 2.4285922050f * m + .4505937099f * s, B = .0259040371f * l + .7827717662f * m - .8086757660f * s, C = hypotf(a, B), h = atan2f(B, a), z = cl(C / .03f, 0, 1);
  float sk = bump(h, -2.05f, .95f) * z, st = bump(h, .95f, .75f) * z, lf = bump(h, 2.15f, .7f) * z;
  float turn = .38f * skv * sk + .35f * stv * st;
  float k = 1.f + sat;
  k *= fmaxf(1.f + .60f * skv * sk + .80f * lfv * lf + .35f * stv * st, 0.f);
  C = fminf(C * fmaxf(k, 0.f), .5f); h += turn; a = C * cosf(h); B = C * sinf(h);
  L = cl(L - .045f * fmaxf(skv, 0.f) * sk, 0.f, 1.2f);
  l = L + .3963377774f * a + .2158037573f * B; m = L - .1055613458f * a - .0638541728f * B; s = L - .0894841775f * a - 1.2914855480f * B; l *= l * l; m *= m * m; s *= s * s;
  o[0] = 4.0767416621f * l - 3.3077115913f * m + .2309699292f * s; o[1] = -1.2684380046f * l + 2.6097574011f * m - .3413193965f * s; o[2] = -.0041960863f * l - .7034186147f * m + 1.7076147010f * s; gamut(o);
}
static float exp10_(float x) { return expf(2.302585093f * cl(x, -6.f, 6.f)); }

#include "film_v1.h"

void nf_colour(const NFPhoto *p, const float d[3], float o[3]) {
  if (p->legacy == 1) {
    v1_nf_colour(p, d, o);
    for (int c = 0; c < 3; c++) if (!isfinite(o[c])) o[c] = 0.f;
    if (p->tools.on) nf_print_colour(&p->tools, p->bw, o);
    return;
  }
  const NDModel *M = model(p); float X[3];
  if (p->bw) { float g = .3f * d[0] + .6f * d[1] + .1f * d[2]; X[0] = X[1] = X[2] = g; } else straight(p, d, X);
  float I = (X[0] + X[1] + X[2]) / 3.f;

  // Film Lab 2: True scene-exposure inversion (stops EV around p->pivot)
  float ev_raw = d_to_ev(M, p->bw, I) - d_to_ev(M, p->bw, p->pivot);
  float ev = cl(p->range, .1f, 10.f) * ev_raw;

  // 1. Exposure: True 1.0 EV per stop across Accurate, Kodak paper, Fuji paper (bounded against overflow)
  ev += cl(p->exposure, -12.f, 12.f);

  // 2. Contrast: Strictly monotonic darkroom multigrade S-curve (0.60x..1.65x)
  float c_sl = cl(p->contrast, -1.5f, 1.5f);
  if (c_sl != 0.f) {
    float grade = powf(1.65f, c_sl);
    ev = ev + (grade - 1.f) * 3.0f * tanhf(ev / 3.0f);
  }

  const int modern = !p->legacy || p->legacy == 3;
  // 3. Older recipes keep their original tone response.
  const int print = !p->legacy && p->tools.tone >= 2;                           // 4.0: Shadows, Whites and Blacks act on the finished print
  float hi_sl = cl(p->highlights, -1.f, 1.f), sh_sl = print ? 0.f : cl(p->shadows, -1.f, 1.f);
  if (hi_sl != 0.f && ev > 0.f) {
    if (!p->legacy) {
      // Bring dense negative detail into range before the paper shoulder.
      // Slope stays >= .68 even at -100. Mid-grey is fixed.
      float t = fmaxf(ev - 1.f, 0.f);
      ev += .32f * hi_sl * t * t / (1.f + t);
    } else if (hi_sl > 0.f || !modern) {
      float t = ev, w_hi = (t * t) / (t * t + 2.25f);
      ev += 1.65f * hi_sl * w_hi;
    } else {
      // Down by the same share everywhere above the middle, so nothing up there goes flat. The curve above took most from a blue sky
      // (it went grey) and hardly anything from what is brightest, so specks stood out
      ev += .5f * hi_sl * (sqrtf(ev * ev + .25f) - .5f);
    }
  }
  if (sh_sl != 0.f && ev < 0.f) {
    float t = -ev, w_sh = (t * t) / (t * t + 2.25f);
    ev += 1.85f * sh_sl * w_sh;
  }

  // 4. Deep-shadow anchor for negative Blacks (C-infinity logistic for smooth unbend() 33^3 LUTs) & highlight-ceiling boost for Whites
  float bk_sl = print ? 0.f : cl(p->blacks, -1.f, 1.f), wh_sl = print ? 0.f : cl(p->whites, -1.f, 1.f);
  if (bk_sl < 0.f) {
    float w_bk = !modern ? 1.f / (1.f + expf((ev + 1.5f) / .85f)) : 1.f / (1.f + expf((ev + 2.8f) / .55f));      // only what is nearly black; it used to pull the middle down as well
    ev += 1.10f * bk_sl * w_bk;
  }
  if (wh_sl > 0.f) {
    float t = fmaxf(ev + (p->legacy ? .5f : -1.f), 0.f), w_wh = (t * t) / (t * t + 4.0f);
    ev += 1.00f * wh_sl * w_wh;
  }

  // 5. Warmth, Tint & Split Toning (clamped against out-of-range NaN/Inf)
  float z = tanhf(ev / 2.2f);
  float dark = cl(.5f - .5f * z, 0, 1), lite = 1 - dark;
  float wr = cl(p->warmth, -2.f, 2.f) + 1.4f * cl(p->shadowWarmth, -2.f, 2.f) * dark * dark + 1.4f * cl(p->highlightWarmth, -2.f, 2.f) * lite * lite;
  float tint = cl(p->tint, -2.f, 2.f) + 1.4f * cl(p->shadowTint, -2.f, 2.f) * dark * dark + 1.4f * cl(p->highlightTint, -2.f, 2.f) * lite * lite;
  wr = cl(wr, -3.f, 3.f); tint = cl(tint, -3.f, 3.f);
  float shift[3] = {.065f * wr + .030f * tint, -.055f * tint, -.085f * wr + .030f * tint}, X0[3] = {X[0], X[1], X[2]};
  if (!p->bw) for (int c = 0; c < 3; c++) X[c] += shift[c];

  float m = (X[0] + X[1] + X[2]) / 3.f, f[NF_FEAT], thin = 1; feat(X, m, f);
  if (p->bw) memset(f, 0, sizeof f);
  else if (p->axis[1] > .2f && p->axis[1] < 1.04f) {
    float unm = cl((1.04f - p->axis[1]) / .14f, 0.f, 1.f);
    float fs = 1.f - .35f * unm;
    for (int k = 0; k < NF_FEAT; k++) f[k] *= fs;
    thin = fs;
  }

  float rich = 1;
  if (modern && c_sl != 0.f) rich = powf(1.65f, .4f * c_sl);                    // on real paper more contrast also means stronger colour

  float mix = p->look == NF_LOOK_ACCURATE ? 1.f : cl(p->lookLess, 0, 1), plain[3];

  // --- Accurate Look ---
  if (mix > 0.f) {
    float Lm = .18f * exp2f(cl(ev, -14.f, 14.f));
    float g[NF_FEAT]; const float *F = f; const float (*C)[3] = M->M;
    if (modern && !p->bw) {
      int id = p->model < 0 || p->model > 5 ? 0 : p->model; for (int c = 0; c < 3; c++) shift[c] *= LIGHT;
      Lm *= deep(M, X0, shift, I, g); for (int k = 0; k < NF_FEAT; k++) g[k] *= thin * rich; F = g; C = ND_DEEP[id / 3][id % 3];
    }
    for (int c = 0; c < 3; c++) { float q = 1; for (int k = 0; k < NF_FEAT; k++) q += F[k] * C[k][c]; q = fmaxf(q, 0); o[c] = Lm * q * q * q; }
    gamut(o);
    float n = !modern ? 1.45f : PRINT, Y = fmaxf(o[0] * LUMA[0] + o[1] * LUMA[1] + o[2] * LUMA[2], 1e-6f);
    float y_raw = soft(Y, n);
    float y = bpc_toe(y_raw, .85f, .032f);
    float hp[3];
    for (int c = 0; c < 3; c++) hp[c] = o[c] * y / Y;
    float mx = brightest(hp, y);
    // A bright strong colour (a yellow petal) does not fit on a screen. Going only towards white turned it pale, so it also prints a little darker.
    // w: only strong warm colours, never clouds, sky or stone
    float warm = cl((hp[0] - hp[2]) / fmaxf(mx, 1e-6f), -1, 1);
    if (modern) { float u = y * y, v = mx * mx, w = fmaxf(warm, 0); u *= u; v *= v; w *= w; w *= w; float k = powf((1 + u * u) / (1 + v * v), KEEP * w / 8); y *= k; y_raw *= k; mx *= k; for (int c = 0; c < 3; c++) hp[c] *= k; }
    // A soft chroma limit avoids a sharp kink when a single channel
    // crosses white between neighbouring LUT entries.
    float a = fmaxf(mx - y, 0.f) / fmaxf(1.f - y, 1e-6f);
    float a3 = a * a * a, t = !modern ? 1.f / cbrtf(1.f + a3) : 1.f / sqrtf(cbrtf(1.f + a3 * a3));
    for (int c = 0; c < 3; c++) hp[c] = y + (hp[c] - y) * t;
    float toe_scale = y / fmaxf(y_raw, 1e-7f);
    float each = !modern ? .35f : .25f + EACH * warm;                            // a curve per channel: keeps yellow yellow, but turns bright blue skies cyan
    for (int c = 0; c < 3; c++) o[c] = (1 - each) * hp[c] + each * soft(o[c], n) * toe_scale;
    highlight_roll(o, .935f);
    for (int c = 0; c < 3; c++) o[c] = plain[c] = cl(o[c], 0.f, 1.f);
  }

  // --- Paper Print Looks (Luminance-based black point compensation + Paper-White Normalization + Smooth Highlight Shoulder) ---
  if (mix < 1.f) {
    paper_init_bounds();
    int is_fuji = p->look == NF_LOOK_FUJI;
    const NDPaper *q = &ND_PAPER[is_fuji]; float D[3];
    int fam = (p->model < 0 ? 0 : p->model) % 3;
    float h_neut = cl(-ev * .120f, -1.25f, 1.15f);
    float g0 = cl((h_neut + 1.3f) / 2.6f * (ND_H - 1), 0, ND_H - 2.001f); int gi = (int)g0; g0 -= gi;
    for (int c = 0; c < 3; c++) {
      float H = q->cal[gi][c] + (q->cal[gi + 1][c] - q->cal[gi][c]) * g0;
      for (int k = 0; k < NF_FEAT; k++) H += .76f * f[k] * q->P[fam][k][c];
      if (H < -.55f) H = -.55f - .45f * tanhf((-H - .55f) / .45f);
      float x = cl((H + 2.2f) / 4.4f * (ND_C - 1), 0, ND_C - 1.001f); int i = (int)x;
      D[c] = q->cur[i][c] + (q->cur[i + 1][c] - q->cur[i][c]) * (x - i);
    }
    o[0] = o[1] = o[2] = 0;
    for (int i = 0; i < ND_WL; i++) {
      float T = expf(-2.302585093f * (q->dye[i][0] * D[0] + q->dye[i][1] * D[1] + q->dye[i][2] * D[2]));
      for (int c = 0; c < 3; c++) o[c] += T * q->rgb[i][c];
    }
    for (int c = 0; c < 3; c++) o[c] /= q->white;
    const float *bp = PAPER_BP[is_fuji];
    float Y0 = fmaxf(o[0] * LUMA[0] + o[1] * LUMA[1] + o[2] * LUMA[2], 0.f);
    float Y_bp = PAPER_YBP[is_fuji], Y_wp = PAPER_YWP[is_fuji];
    float w_dmax = expf(-Y0 / .018f);
    for (int c = 0; c < 3; c++) o[c] -= (bp[c] - Y_bp) * w_dmax;
    float Y1 = fmaxf(o[0] * LUMA[0] + o[1] * LUMA[1] + o[2] * LUMA[2], 1e-7f);
    float Y_new = fmaxf(Y1 - Y_bp, 0.f) / (Y_wp - Y_bp);
    float bpc_sc = Y_new / Y1;
    for (int c = 0; c < 3; c++) o[c] *= bpc_sc;
    gamut(o);
    highlight_roll(o, .915f);
    float Yp = fmaxf(o[0] * LUMA[0] + o[1] * LUMA[1] + o[2] * LUMA[2], 1e-6f);
    float yt = is_fuji ? bpc_toe(Yp, .76f, .038f) : bpc_toe(Yp, .90f, .048f);
    float sc = yt / Yp;
    for (int c = 0; c < 3; c++) o[c] = cl(o[c] * sc, 0.f, 1.f);
    if (mix > 0.f) for (int c = 0; c < 3; c++) o[c] += mix * (plain[c] - o[c]);
  }

  if (!p->bw) natural(p, o);
  else if (wr != 0 || tint != 0) {
    float Y = cl(o[0] * LUMA[0] + o[1] * LUMA[1] + o[2] * LUMA[2], 0.f, 1.f), a = 1.8f * (1 - Y * Y);
    float t[3] = {exp10_(a * (.065f * wr + .030f * tint)), exp10_(-a * .055f * tint), exp10_(a * (-.085f * wr + .030f * tint))};
    float y = fmaxf(t[0] * LUMA[0] + t[1] * LUMA[1] + t[2] * LUMA[2], 1e-6f);
    for (int c = 0; c < 3; c++) o[c] = Y * t[c] / y;
  }

  // 6. Display Whites fade & Blacks lift/crush + NaN guard
  // Use the actual print brightness for the broad part of Highlights.
  // A smooth, monotone change between middle grey and white across all papers.
  // Preserve channel ratios when darkening, and leave room for saturated colours.
  if (!p->legacy && hi_sl != 0.f) {
    float Y = o[0]*LUMA[0] + o[1]*LUMA[1] + o[2]*LUMA[2];
    float t = cl((Y - .18f) / .82f, 0.f, 1.f);
    float delta = 1.05f * hi_sl * t*t * (1.f-t) * (1.f-.5f*t);
    if (delta > 0) delta *= (1.f - cl(brightest(o,Y), Y, 1.f)) / fmaxf(1.f-Y, 1e-6f);
    for (int c = 0; c < 3; ++c) o[c] *= 1.f + delta / fmaxf(Y, 1e-6f);
  }
  if (wh_sl < 0.f) {
    float Y = o[0] * LUMA[0] + o[1] * LUMA[1] + o[2] * LUMA[2];
    float k = 1.f + (p->legacy ? .45f * wh_sl * Y : .30f * wh_sl * Y * Y);
    for (int c = 0; c < 3; c++) o[c] *= k;
  }
  float bk = .055f * bk_sl;
  if (modern) { // lifts or deepens the blacks and leaves the middle alone
    float Y = fmaxf(o[0] * LUMA[0] + o[1] * LUMA[1] + o[2] * LUMA[2], 0.f), add = (bk > 0 ? bk : .3f * bk) * expf(-Y / .09f); for (int c = 0; c < 3; c++) o[c] += add; bk = 0;
  }
  for (int c = 0; c < 3; c++) {
    float v = bk > 0 ? bk + o[c] * (1.f - bk) : (o[c] + bk * (1.f - o[c]));
    o[c] = isfinite(v) ? cl(v, 0.f, 1.f) : 0.f;
  }
  if (print) nf_print_tone(p, o);
  if (p->tools.on) nf_print_colour(&p->tools, p->bw, o);
}
float nf_stop(const NFPhoto *p, float grey[3]) {
  const NDModel *M = model(p); float mid = cl(p->pivot, .05f, 2.2f), r = cl(p->range, .1f, 10.f), e = d_to_ev(M, p->bw, mid);
  for (int c = 0; c < 3; c++) {
    grey[c] = 1; if (p->bw || c == 1) continue;
    const float *a = p->axis + (c ? 3 : 0), light = p->light[c ? 1 : 0] * p->lightAmount; float lo = 0, hi = 3;
    for (int i = 0; i < 24; i++) { float m = .5f * (lo + hi); if (bend(a, m, light) < mid) lo = m; else hi = m; }
    float k = (bend(a, lo + .02f, light) - bend(a, fmaxf(lo - .02f, 0), light)) / (lo + .02f - fmaxf(lo - .02f, 0)); grey[c] = 1 / cl(k, .4f, 2.5f);
  }
  return cl(.5f * (ev_to_d(M, p->bw, e + 1 / r) - ev_to_d(M, p->bw, e - 1 / r)), .02f, .8f);
}

/* ---- ready-made styles (Audit.swift checks Cinema shadowWarmth=-0.5 compat) ---- */
typedef struct { const char *name; int look; float contrast, highlights, shadows, blacks, warmth, tint, shadowWarmth, highlightWarmth, saturation, lookLess, whites, shadowTint, highlightTint; } Style;
static const Style STYLE[2][NF_STYLES] = {{
  {"Natural", 0},
  {"Soft", 0, -.40f, -.10f, .10f, .05f, 0, 0, 0, 0, .04f},
  {"Punchy", 0, .28f, .05f, 0, -.25f, 0, 0, 0, 0, .15f},
  {"Matte", 0, -.10f, -.15f, .10f, .65f, .05f, 0, -.1f, .1f, -.05f, 0, -.45f},
  {"Cinema", 1, .15f, -.20f, .05f, .15f, 0, 0, -.50f, .35f, 0, .25f, -.15f, -.18f, 0},
  {"Golden", 1, 0, -.10f, .08f, 0, .25f, .04f, .10f, .30f, .12f, .35f},
  {"Airy", 2, -.25f, .10f, .30f, .15f, -.05f, 0, -.12f, 0, 0, .35f, .10f},
  {"Film", 0, .06f, 0, 0, -.10f, 0, 0, -.16f, .16f, .20f},
  {"Rich", 0, .10f, 0, -.22f, -.20f, 0, 0, -.06f, .08f, .30f},
  {"Flat", 0, -.90f},
  // the general character of Negative Lab Pro's Basic setting, set by hand from how it prints known greys: brighter middle, clean whites, strong colour, cool dark and warm light parts.
  // Not its colour balance, which it guesses anew for every photo
  {"NLP-like", 0, -.06f, 0, .30f, -.06f, .15f, .04f, -.50f, .21f, .33f, 0, .38f, 0, -.04f}}, {
  {"Natural", 0},
  {"Soft", 0, -.35f, -.15f, .15f, .10f},
  {"Hard", 0, .50f, .05f, 0, -.35f},
  {"Matte", 0, -.10f, -.15f, .10f, .65f, 0, 0, 0, 0, 0, 0, -.45f},
  {"Sepia", 0, 0, 0, .05f, .15f, .75f, .08f, 0, .40f, 0, 0, -.15f},
  {"Selenium", 0, .15f, 0, 0, -.15f, 0, .18f, -.12f, 0, 0, 0, 0, .35f},
  {"Cold", 0, .10f, 0, .05f, 0, -.60f, -.20f, -.50f, -.25f},
  {"Platinum", 0, -.15f, -.10f, .10f, .20f, .22f, .03f},
  {"Rich", 0, .20f, 0, -.22f, -.20f},
  {"Flat", 0, -.90f},
  {"NLP-like", 0, -.06f, 0, .30f, -.06f, 0, 0, 0, 0, 0, 0, .38f}}};
/* Shadows, Whites and Blacks of the same styles for the tools of 4.0, fitted so that the print stays the same. Only Punchy, Rich, Hard and Film differ: their darks used to be cut off */
static const float STYLE4[2][NF_STYLES][3] = {
  {{0}, {0, 0, .19f}, {.05f, 0, -.65f}, {-.48f, -.50f, .98f}, {-.28f, -.16f, .40f}, {.08f, 0, .01f}, {.11f, .05f, .43f}, {.05f, 0, -.35f}, {-.04f, 0, -.75f}, {0}, {.30f, .14f, .01f}},
  {{0}, {0, 0, .31f}, {.05f, 0, -.80f}, {-.39f, -.48f, .95f}, {-.21f, -.16f, .37f}, {.08f, 0, -.50f}, {.03f, 0, .02f}, {-.18f, 0, .46f}, {-.04f, 0, -.75f}, {0}, {.18f, .15f, .15f}}};
const char *nf_style_name(int bw, int i) { return i < 0 || i >= NF_STYLES ? NULL : STYLE[!!bw][i].name; }
void nf_style(NFPhoto *p, int i) { if (i < 0 || i >= NF_STYLES) return; const Style *s = &STYLE[!!p->bw][i]; float light = p->lightAmount, detail = p->detail; NFPhoto q = *p; q.contrast = q.highlights = q.shadows = q.blacks = q.warmth = q.tint = 0; memset(&q.shadowWarmth, 0, offsetof(NFPhoto, dust) - offsetof(NFPhoto, shadowWarmth)); q.lightAmount = light; q.detail = detail;
  q.look = s->look; q.contrast = s->contrast; q.highlights = s->highlights; q.shadows = s->shadows; q.blacks = s->blacks; q.warmth = s->warmth; q.tint = s->tint; q.shadowWarmth = s->shadowWarmth; q.highlightWarmth = s->highlightWarmth; q.saturation = s->saturation; q.lookLess = s->lookLess; q.whites = s->whites; q.shadowTint = s->shadowTint; q.highlightTint = s->highlightTint;
  if (!q.legacy) { const float *t = STYLE4[!!p->bw][i]; q.shadows = t[0]; q.whites = t[1]; q.blacks = t[2]; q.tools.tone = 2; if (!q.tools.on) { q.tools.on = 1; q.tools.radius = 3; q.tools.middle = .5f; } }
  *p = q; }
void nf_renew(NFPhoto *p) {
  if (!p->legacy) return;
  if (p->legacy == 3) { p->legacy = 0; return; }
  p->legacy = 0; if (fabsf(p->lightAmount - .5f) < 1e-4f) p->lightAmount = HALF;
  if (!p->bw) { const NDModel *M = model(p); float day = cl((p->pivot - .20f) / .18f, 0.f, 1.f); p->pivot = cl(ev_to_d(M, 0, d_to_ev(M, 0, p->pivot) - (LIFT - .08f) * day), .01f, 2.2f); }
}
int nf_match(NFPhoto *p, const NFPhoto *from) {
  NFPhoto q = *from; if (p->legacy && !q.legacy) nf_renew(p); else if (q.legacy && !p->legacy) nf_renew(&q);
  q.tools = p->tools; q.dust = p->dust; q.fringe = p->fringe; q.chroma = p->chroma; q.grain = p->grain;
  int same = p->legacy == q.legacy && p->model == q.model && !memcmp(p->axis, q.axis, sizeof p->axis); memcpy(q.rim, p->rim, sizeof q.rim); memcpy(q.axis, p->axis, sizeof q.axis); q.model = p->model;
  if (!same) { q.legacy = p->legacy; q.light[0] = p->light[0]; q.light[1] = p->light[1]; q.pivot = p->pivot; q.range = p->range; } *p = q; return same; }
int nf_load(const double *v, int n, NFPhoto *p) {
  memset(p, 0, sizeof *p); if (!v || (n != NF_FIRST && n != NF_PREVIOUS && n != NF_VALUES) || (v[0] != 1 && v[0] != 2 && v[0] != 3 && v[0] != NF_VERSION)) return 0; for (int i = 0; i < n; i++) if (!(fabs(v[i]) < 1e6)) return 0;
  if (n == NF_VALUES && (fabs(v[36]) > 1 || fabs(v[37]) > 1 || v[36] != (int)v[36] || v[37] != (int)v[37] || v[38] < 0 || v[38] > 1 || v[39] < 0 || v[39] > 1)) return 0;
  if (v[12] < 0 || v[12] > 5 || v[12] != (int)v[12] ||
      v[13] < 0 || v[13] >= NF_LOOKS || v[13] != (int)v[13] ||
      (v[14] != 0 && v[14] != 1) || fabs(v[15]) >= 20 || v[17] <= .1 || v[17] >= 10) return 0;
  for (int i = 0; i < 3; i++) p->rim[i] = (float)v[1 + i]; for (int i = 0; i < 6; i++) p->axis[i] = (float)v[4 + i]; p->light[0] = (float)v[10]; p->light[1] = (float)v[11];
  p->legacy = v[0] < NF_VERSION ? (int)v[0] : 0;
  p->model = (int)v[12]; p->look = (int)v[13]; p->bw = (int)v[14]; float *f = &p->exposure; for (int i = 15; i < n; i++) f[i - 15] = (float)v[i]; return p->rim[0] > 0 && p->rim[1] > 0 && p->rim[2] > 0;
}
void nf_save(const NFPhoto *p, double *v) {
  v[0] = p->legacy ? p->legacy : NF_VERSION; for (int i = 0; i < 3; i++) v[1 + i] = p->rim[i]; for (int i = 0; i < 6; i++) v[4 + i] = p->axis[i]; v[10] = p->light[0]; v[11] = p->light[1];
  v[12] = p->model; v[13] = p->look; v[14] = p->bw; const float *f = &p->exposure; for (int i = 15; i < NF_VALUES; i++) v[i] = f[i - 15];
}

/* ---- a folder of scans ---- */
int nf_scan(const uint16_t *im, int w, int h, const float *crop, NFScan *s) {
  static const float one[3] = {1, 1, 1}; int n = nf_edge(im, w, h, &s->edge); float r[4]; memcpy(r, s->edge.rect, sizeof r);
  if (crop) { r[0] = fmaxf(crop[0], 0); r[1] = fmaxf(crop[1], 0); r[2] = fminf(crop[2], 1); r[3] = fminf(crop[3], 1); }
  if (r[2] - r[0] < .05f || r[3] - r[1] < .05f) { r[0] = r[1] = .05f; r[2] = r[3] = .95f; } nf_grid(im, w, h, r, one, s->grid); return n;
}
static int mask(const NFEdge *e, float *q) { float best = 9, t[2]; int k = 0; for (int i = 0; i < 4; i++) if (e->has[i]) { tone2(e->side[i], t); if (t[1] - t[0] < best) { best = t[1] - t[0]; q[0] = t[0]; q[1] = t[1]; k = 1; } } return k; }
#define NEAR 8
#define SHORT 12
#define OTHER .02f
static float jump(const float *t, const char *ok, int lo, int hi, int i) { float v[2][2][NEAR]; int k[2] = {0, 0}; for (int j = i - 1; j >= lo && k[0] < NEAR; j--) if (ok[j]) { v[0][0][k[0]] = t[2 * j]; v[0][1][k[0]++] = t[2 * j + 1]; } for (int j = i; j < hi && k[1] < NEAR; j++) if (ok[j]) { v[1][0][k[1]] = t[2 * j]; v[1][1][k[1]++] = t[2 * j + 1]; }
  if (k[0] < 4 || k[1] < 4) return 0; float d = 0; for (int c = 0; c < 2; c++) d = fmaxf(d, fabsf(pct(v[0][c], k[0], .5f) - pct(v[1][c], k[1], .5f))); return d; }
#ifndef PIN_SLOPE
#define PIN_SLOPE .05
#define PIN_BEND .15
#endif
#define SAME .012f
static const NFPhoto *seen(const float *rim, int cam, const NFPhoto *known, int nk) { float a[2], b[2], best = SAME; const NFPhoto *f = NULL; tone2(rim, a); for (int i = 0; i < nk; i++) if (known[i].model / 3 == cam && !known[i].bw && known[i].rim[1] > 0) { tone2(known[i].rim, b); float d = fmaxf(fabsf(a[0] - b[0]), fabsf(a[1] - b[1])); if (d < best) { best = d; f = known + i; } } return f; }

/* Stray light can make a film holder look like dense film. It is taken for a holder when it fills one side of the picture, is far denser than
   everything else, and hardly anything lies in between. It and the cells it touches are marked opaque */
static void holder(float *g) {
  unsigned char on[NF_GRID]; float v[NF_GRID]; for (int i = 0; i < NF_GRID; i++) v[i] = g[3 * i + 1];
  float top = pct(v, NF_GRID, .985f); if (top < 1.75f) return;
  int hi = 0, mid = 0, side = 0, k; for (int i = 0; i < NF_GRID; i++) { float y = g[3 * i + 1]; on[i] = y > top - .35f; hi += on[i]; mid += !on[i] && y > top - .8f; }
  if (hi < NF_GRID / 25 || mid > .4f * hi) return;
  k = 0; for (int x = 0; x < NF_GRID_W; x++) k += on[x]; side |= k > .7f * NF_GRID_W; k = 0; for (int x = 0; x < NF_GRID_W; x++) k += on[NF_GRID - 1 - x]; side |= k > .7f * NF_GRID_W;
  k = 0; for (int y = 0; y < NF_GRID_H; y++) k += on[y * NF_GRID_W]; side |= k > .7f * NF_GRID_H; k = 0; for (int y = 0; y < NF_GRID_H; y++) k += on[y * NF_GRID_W + NF_GRID_W - 1]; side |= k > .7f * NF_GRID_H;
  if (!side) return;
  for (int y = 0; y < NF_GRID_H; y++) for (int x = 0; x < NF_GRID_W; x++) { int near = 0; for (int b = y - 1; b <= y + 1; b++) for (int a = x - 1; a <= x + 1; a++) if (a >= 0 && b >= 0 && a < NF_GRID_W && b < NF_GRID_H) near |= on[b * NF_GRID_W + a]; if (near) g[3 * (y * NF_GRID_W + x) + 1] = 9; }
}
/* One roll out of a longer row of the same family. The family curve is the starting point. The offset stays where it is: in a few photos it cannot be told
   from the colour of the light, and six night shots once turned the daylight photos of their roll teal. The slopes move as far as the number of photos supports */
static void roll_of(const float *g, int n, const NFPhoto *family, NFRoll *R, float *light) {
  int *idx = malloc(sizeof(int) * (size_t)(n + 1)), m = 0; float tmp[NF_GRID], *lt = calloc((size_t)n * 2 + 2, sizeof(float));
  memcpy(R->axis, family->axis, sizeof R->axis); R->model = family->model; memset(light, 0, sizeof(float) * 2 * (size_t)n);
  if (idx && lt) {
    for (int i = 0; i < n; i++) if (varied(g + (size_t)i * 3 * NF_GRID, tmp)) idx[m++] = i;
    double few = 40. / (m > 0 ? m : 1), lam[3] = {1e3, PIN_SLOPE * few, PIN_BEND * few};
    if (m > 0) line_reg(g, idx, m, family->axis, lam, 0, R->axis, lt);
    for (int i = 0; i < m; i++) { light[2 * idx[i]] = lt[2 * i]; light[2 * idx[i] + 1] = lt[2 * i + 1]; }
  }
  free(idx); free(lt);
}
static void one_film(const NFScan *s, int cam, int n, const NFPhoto *known, int nk, const NFPhoto *family, NFPhoto *out) {
  NFEdge *e = malloc(sizeof *e * n); float *g = malloc(sizeof(float) * n * NF_GRID * 3), *l = calloc((size_t)n * 2 + 2, sizeof(float));
  NFRoll R = {.model = 3 * cam};
  if (!e || !g || !l) { free(e); free(g); free(l); return; }
  for (int i = 0; i < n; i++) e[i] = s[i].edge;
  int own = nf_roll_edge(e, n);
  if (!own) for (int i = 0; i < n; i++) { float v[NF_GRID]; for (int c = 0; c < 3; c++) { for (int k = 0; k < NF_GRID; k++) v[k] = s[i].grid[3 * k + c]; e[i].rim[c] = powf(10, .03f - pct(v, NF_GRID, .004f)); } }
  for (int i = 0; i < n; i++) for (int k = 0; k < NF_GRID * 3; k++) g[(size_t)i * NF_GRID * 3 + k] = s[i].grid[k] + log10f(fmaxf(e[i].rim[k % 3], 1e-9f));
  for (int i = 0; i < n; i++) holder(g + (size_t)i * NF_GRID * 3);

  // Film Lab 2: Universal Stock Classification (B&W vs Bordered/Borderless Unmasked Color vs Masked C-41)
  int is_bw = 0; float bR_med = 1.f;
  classify_roll_stats(g, n, &is_bw, &bR_med);
  // Compute roll median R/B (works BOTH with detected film rebate own>0 AND on borderless crops own==0!)
  float *rbs = malloc(sizeof(float) * (size_t)(n + 1));
  float rb = e[n / 2].rim[0] / fmaxf(e[n / 2].rim[2], 1e-9f);
  if (rbs) {
    for (int i = 0; i < n; i++) rbs[i] = e[i].rim[0] / fmaxf(e[i].rim[2], 1e-9f);
    rb = pct(rbs, n, .5f);
    free(rbs);
  }
  // Filter-invariant unmasked detection: requires BOTH low rim R/B (< 1.65) AND non-masked empirical density slope (bR_med < 0.98).
  // Immune to 80B blue cooling filter on masked C-41 (where R/B drops to ~1.35 but bR_med remains ~1.22!),
  // AND detects both bordered (own>0) AND borderless cropped (own==0) Harman Phoenix 200 (R/B ~ 0.85, bR_med ~ 0.79)!
  if (family) is_bw = family->bw;
  int is_unmasked = !is_bw && rb < 1.65f && bR_med < .98f;

  if (is_bw) {
    static const float id_axis[6] = {0, 1, 0, 0, 1, 0};
    memcpy(R.axis, id_axis, sizeof R.axis);
    R.model = 3 * cam;
  } else if (family) {
    roll_of(g, n, family, &R, l);
  } else if (is_unmasked) {
    static const float unm_prior[6] = {0, 1, 0, 0, 1, 0};
    static const double unm_lam[3] = {.008, .002, .02};
    int *idx = malloc(sizeof(int) * (size_t)(n + 1)); float tmp[NF_GRID], *lt = calloc((size_t)n * 2 + 2, sizeof(float));
    int m = 0;
    if (idx && lt) {
      for (int i = 0; i < n; i++) if (varied(g + (size_t)i * 3 * NF_GRID, tmp)) idx[m++] = i;
      if (m > 0) {
        line_reg(g, idx, m, unm_prior, unm_lam, 1, R.axis, lt);
        for (int i = 0; i < m; i++) { l[2 * idx[i]] = lt[2 * i]; l[2 * idx[i] + 1] = lt[2 * i + 1]; }
      } else memcpy(R.axis, unm_prior, sizeof R.axis);
    } else memcpy(R.axis, unm_prior, sizeof R.axis);
    free(idx); free(lt);
    R.model = 3 * cam;
  } else {
    nf_roll_known(g, NULL, n, own ? seen(e[n / 2].rim, cam, known, nk) : NULL, &R, l);
  }

  for (int i = 0; i < n; i++) {
    NFPhoto *p = out + i;
    memcpy(p->rim, e[i].rim, sizeof p->rim);
    memcpy(p->axis, R.axis, sizeof p->axis);
    p->light[0] = l[2 * i]; p->light[1] = l[2 * i + 1];
    p->model = R.model; p->bw = is_bw; p->lightAmount = HALF;
    nf_expose(g + (size_t)i * NF_GRID * 3, p);
    if (!is_bw) p->warmth = .10f; // a starting preference, not part of calibration
  }
  free(e); free(g); free(l);
}
int nf_film(const NFScan *s, const int *cam, int n, NFPhoto *out, int *film) { return nf_film_known(s, cam, n, NULL, 0, out, film); }
int nf_film_known(const NFScan *s, const int *cam, int n, const NFPhoto *known, int nk, NFPhoto *out, int *film) { return nf_film_timed(s, cam, NULL, n, known, nk, out, film); }
int nf_film_timed(const NFScan *s, const int *cam, const double *when, int n, const NFPhoto *known, int nk, NFPhoto *out, int *film) {
  float *t = calloc((size_t)n * 2 + 2, sizeof(float)); char *ok = calloc((size_t)n + 1, 1); if (!t || !ok) { free(t); free(ok); return 0; } int films = 0;
  memset(out, 0, sizeof *out * n); for (int i = 0; i < n; i++) { ok[i] = (char)mask(&s[i].edge, t + 2 * i); out[i].range = 1; }
  NFPhoto family; int *cut = malloc(sizeof(int) * (n + 1)); float *v = malloc(sizeof(float) * (n + 1)); if (!cut || !v) { free(t); free(ok); free(cut); free(v); return 0; }
  for (int a = 0; a < n;) { int end = a + 1; while (end < n && (cam ? cam[end] == cam[a] : 1)) end++;
    int m = 0; cut[m++] = a; for (int i = a + 4; i + 4 <= end; i++) { float d = jump(t, ok, cut[m - 1], end, i); if (d < OTHER) continue; int at = i; for (int j = i + 1; j < end && j < i + NEAR; j++) { float f = jump(t, ok, cut[m - 1], end, j); if (f > d) { d = f; at = j; } } cut[m++] = at; i = at + 3; }
    cut[m] = end;
    while (m > 1) { float best = 9; int bi = -1; for (int i = 0; i + 1 < m; i++) { float d = 0, mid[2]; for (int c = 0; c < 2; c++) { for (int q = 0; q < 2; q++) { int k = 0; for (int j = cut[i + q]; j < cut[i + q + 1]; j++) if (ok[j]) v[k++] = t[2 * j + c]; mid[q] = pct(v, k, .5f); } d = fmaxf(d, fabsf(mid[0] - mid[1])); }
        int shortest = cut[i + 1] - cut[i] < cut[i + 2] - cut[i + 1] ? cut[i + 1] - cut[i] : cut[i + 2] - cut[i + 1]; if (shortest < SHORT) d *= .001f; if (d < best) { best = d; bi = i; } }
      if (best >= 1.4f * OTHER) break; memmove(cut + bi + 1, cut + bi + 2, sizeof(int) * (m - bi - 1)); m--; }
    for (int i = 1; i < m; i++) { float mid[2][2]; for (int q = 0; q < 2; q++) for (int c = 0; c < 2; c++) { int k = 0; for (int j = cut[i - 1 + q]; j < cut[i + q]; j++) if (ok[j]) v[k++] = t[2 * j + c]; mid[q][c] = pct(v, k, .5f); }
      int lo = cut[i] - NEAR > cut[i - 1] + 1 ? cut[i] - NEAR : cut[i - 1] + 1, hi = cut[i] + NEAR < cut[i + 1] - 1 ? cut[i] + NEAR : cut[i + 1] - 1, at = cut[i]; float sum = 0, best = 1e9f;
      for (int j = lo; j <= hi; j++) { if (sum < best - 1e-6f) { best = sum; at = j; } if (ok[j]) sum += fminf(hypotf(t[2 * j] - mid[0][0], t[2 * j + 1] - mid[0][1]), .1f) - fminf(hypotf(t[2 * j] - mid[1][0], t[2 * j + 1] - mid[1][1]), .1f); } cut[i] = at; }
    // A family may contain multiple emulsions or processing batches. Fit
    // each section's density curves independently, even on the same camera.
    int *part = malloc(sizeof(int)*(end-a));
    if (part) {
      for (int i=0;i<m;i++) for (int j=cut[i];j<cut[i+1];j++) part[j-a]=i;
      nf_rolls_timed(s+a,part,when ? when+a : NULL,end-a,part);
    }
    for (int i=0;i<m;i++) for (int start=cut[i], whole=1; start<cut[i+1];) {
      int stop=start+1, first=start==cut[i];
      while (stop<cut[i+1] && (!part || part[stop-a]==part[start-a])) ++stop;
      if (first) {
        // All photos of the family together first; that is also the answer when it is a single roll.
        one_film(s+start,cam ? cam[a]==1 : 0,cut[i+1]-start,known,nk,NULL,out+start);
        whole = stop==cut[i+1]; family=out[start];
      }
      if (!whole) one_film(s+start,cam ? cam[a]==1 : 0,stop-start,known,nk,&family,out+start);
      if (film) for (int j=start;j<stop;j++) film[j]=films;
      films++; start=stop;
    }
    free(part);
    a = end; }
  free(cut); free(v);
  free(t); free(ok); return films;
}
/* ---- which roll a photo is on ----
   Rolls of the same make still differ a little: every roll leaves the bath with its own film base colour. nf_film only splits where the colour science
   must change, so this looks for much smaller steps: the split of the whole row that explains all film edges best, where a photo with a bad edge counts little */
enum { ROLL_LEAST = 10, ROLL_MOST = 250 };
#define ROLL_COST 52.f
#define ROLL_STEP .008f
#define ROLL_NOISE .003f
static int by_float(const void *a, const void *b) { float x = *(const float *)a, y = *(const float *)b; return (x > y) - (x < y); }
/* Where one roll ends and the next begins, from everything that is known at once (dynamic programming over all possible sets of cuts):
   - the colour of the clear film edge, red and blue against green, which differs from film to film and from batch to batch;
   - how contrasty red and blue are against green in the picture, which differs from emulsion to emulsion;
   - the pause before each scan: loading the next roll takes longer than moving to the next photo;
   - how many photos fit on a roll.
   Each photo costs what it differs from the middle of its roll, never more than a fixed amount, so a few odd photos cannot make a roll. Each cut costs something too,
   and less where a long pause speaks for it */
#ifndef RC_COST
#define RC_COST 50.f
#define RC_PAUSE 30.f
#define RC_LONG 70.f
#define RC_SLOPE .55f
#endif
enum { ROLL_FULL = 41 };                                        // 36 and a few more; some cameras and hand loading give 40
static float roll_long(int k) { return k <= ROLL_FULL ? 0 : RC_LONG * (fminf((k - ROLL_FULL) / 8.f, 1) + fmaxf(k - 2 * ROLL_FULL, 0) / 38.f); }
static int slopes(const NFScan *p, float out[2]) {               // red and blue contrast against green of one photo
  static _Thread_local float v[3][NF_GRID]; float d[3]; int n = 0;
  for (int j = 0; j < NF_GRID; j++) { const float *g = p->grid + 3 * j; float y = g[1] + log10f(fmaxf(p->edge.rim[1], 1e-8f)); if (!(y > .05f && y < 1.5f && isfinite(g[0]) && isfinite(g[2]))) continue; for (int c = 0; c < 3; c++) v[c][n] = g[c]; n++; }
  if (n < 100) return 0;
  for (int c = 0; c < 3; c++) { qsort(v[c], n, sizeof(float), by_float); d[c] = v[c][n * 85 / 100] - v[c][n * 15 / 100]; }
  if (d[1] < .12f) return 0;
  out[0] = d[0] / d[1]; out[1] = d[2] / d[1]; return 1; }
/* t: red and blue of the film edge for m photos. pause: seconds before each, or NULL. cut gets the first photo of each roll and m after the last; gives the number of rolls */
static int roll_cuts(const NFScan *s, const int *at, const float *t, const float *pause, int m, int *cut) {
  cut[0] = 0; cut[1] = m; if (m < 2 * ROLL_LEAST) return 1;
  float *x = malloc(sizeof(float) * 4 * m), *best = malloc(sizeof(float) * (m + 1)), *v = malloc(sizeof(float) * 5 * (m + 1)), *cost = malloc(sizeof(float) * (m + 1)); int *from = malloc(sizeof(int) * (m + 1)), k = 1;
  if (!x || !best || !v || !cost || !from) { free(x); free(best); free(v); free(cost); free(from); return 1; }
  float noise[4], use[4] = {1, 1, RC_SLOPE, RC_SLOPE};
  for (int i = 0; i < m; i++) { x[4 * i] = t[2 * i]; x[4 * i + 1] = t[2 * i + 1]; if (!slopes(s + at[i], x + 4 * i + 2)) x[4 * i + 2] = x[4 * i + 3] = NAN; }
  for (int c = 0; c < 4; c++) { int n = 0; for (int i = 0; i + 1 < m; i++) { float d = fabsf(x[4 * i + 4 + c] - x[4 * i + c]); if (d == d) v[n++] = d; } noise[c] = fmaxf(c < 2 ? ROLL_NOISE : .03f, 1.05f * pct(v, n, .5f)); }
  float usual = 0; if (pause) { int n = 0; for (int i = 1; i < m; i++) if (pause[i] > 0) v[n++] = pause[i]; if (n > 7) usual = fmaxf(pct(v, n, .5f), 4); }
  for (int i = 0; i <= m; i++) cost[i] = RC_COST - (usual > 0 && i > 0 && i < m && pause[i] > 0 ? RC_PAUSE * cl((log2f(pause[i] / usual) - 1.f) / 2.2f, 0, 1) : 0);
  for (int b = 0; b <= m; b++) { best[b] = b ? 1e30f : -cost[0]; from[b] = 0; }
  for (int a = 0; a + ROLL_LEAST <= m; a++) { if (best[a] > 1e29f) continue; int n[4] = {0}; float *o[4] = {v, v + m + 1, v + 2 * (m + 1), v + 3 * (m + 1)};
    for (int b = a; b < m && b - a < ROLL_MOST; b++) { for (int c = 0; c < 4; c++) { float z = x[4 * b + c]; if (z != z) continue; int i = n[c]; while (i > 0 && o[c][i - 1] > z) { o[c][i] = o[c][i - 1]; i--; } o[c][i] = z; n[c]++; }
      int len = b - a + 1; if (len < ROLL_LEAST) continue; float q[4], sum = best[a] + cost[a] + roll_long(at[b] - at[a] + 1); for (int c = 0; c < 4; c++) q[c] = !n[c] ? 0 : n[c] & 1 ? o[c][n[c] / 2] : .5f * (o[c][n[c] / 2 - 1] + o[c][n[c] / 2]);
      for (int i = a; i <= b && sum < best[b + 1]; i++) for (int c = 0; c < 4; c++) { float z = (x[4 * i + c] - q[c]) / noise[c]; if (z == z) sum += use[c] * fminf(z * z, 9); }
      if (sum < best[b + 1]) { best[b + 1] = sum; from[b + 1] = a; } } }
  k = 0; for (int b = m; b > 0; b = from[b]) k++;
  { int i = k; cut[k] = m; for (int b = m; b > 0; b = from[b]) cut[--i] = from[b]; }
  free(x); free(best); free(v); free(cost); free(from); return k;
}
int nf_rolls(const NFScan *s, const int *film, int n, int *roll) { return nf_rolls_timed(s, film, NULL, n, roll); }
int nf_rolls_timed(const NFScan *s, const int *film, const double *when, int n, int *roll) {
  if (n < 1) return 0;
  float *t = malloc(sizeof(float) * 2 * (n + 1)); int *at = malloc(sizeof(int) * (n + 1)), *cut = malloc(sizeof(int) * (n + 2)), rolls = 0; if (!t || !at || !cut) { free(t); free(at); free(cut); for (int i = 0; i < n; i++) roll[i] = film ? film[i] : 0; return film ? film[n - 1] + 1 : 1; }
  for (int a = 0; a < n;) { int end = a + 1, m = 0; while (end < n && (!film || film[end] == film[a])) end++;
    for (int i = a; i < end; i++) if (mask(&s[i].edge, t + 2 * m) && isfinite(t[2 * m]) && isfinite(t[2 * m + 1])) at[m++] = i;
    // the longest pause since the photo before, also over photos without a film edge
    float *pause = when && m ? calloc((size_t)m, sizeof(float)) : NULL; if (pause) for (int i = 1; i < m; i++) for (int j = at[i - 1] + 1; j <= at[i]; j++) if (when[j] > 0 && when[j - 1] > 0) pause[i] = fmaxf(pause[i], (float)(when[j] - when[j - 1]));
    int k = m ? roll_cuts(s, at, t, pause, m, cut) : 1, c = 0; for (int i = a; i < end; i++) { while (c + 1 < k && i >= at[cut[c + 1]]) c++; roll[i] = rolls + c; }
    free(pause); rolls += k; a = end; }
  free(t); free(at); free(cut); return rolls;
}
static float encd(float x) { return x <= .0031308f ? 12.92f * x : 1.055f * powf(x, 1 / 2.4f) - .055f; }
static double decd(double x) { return x <= .04045 ? x / 12.92 : pow((x + .055) / 1.055, 2.4); }
#define D_KNEE 1.8f
#define T_KNEE .9375f
/* the steps are closer together near clear film, where dark colours change fastest */
#define CLOSE 2.5f
static float place(double d) { return cl((float)(d < D_KNEE ? log1p(CLOSE * fmax(d - D_LOW, 0) / (D_KNEE - D_LOW)) / log1p(CLOSE) * T_KNEE : T_KNEE + (d - D_KNEE) / (D_HIGH - D_KNEE) * (1 - T_KNEE)), 0, 1); }
static float unplace(float t) { return t < T_KNEE ? D_LOW + expm1f(t / T_KNEE * log1pf(CLOSE)) / CLOSE * (D_KNEE - D_LOW) : D_KNEE + (t - T_KNEE) / (1 - T_KNEE) * (D_HIGH - D_KNEE); }
typedef struct { const NFPhoto *p; int N; float *lut; } Bake;
static void plane(void *x, int i, int wk) { (void)wk; Bake *b = x; int N = b->N; float *o = b->lut + (size_t)3 * i * N * N, s = 1.f / (N - 1), c[3];
  for (int j = 0; j < N; j++) for (int k = 0; k < N; k++, o += 3) { float d[3] = {unplace(s * i), unplace(s * j), unplace(s * k)}; nf_colour(b->p, d, c);
    o[0] = encd(cl(.5293f * c[0] + .3301f * c[1] + .1406f * c[2], 0, 1)); o[1] = encd(cl(.0983f * c[0] + .8734f * c[1] + .0283f * c[2], 0, 1)); o[2] = encd(cl(.0169f * c[0] + .1177f * c[1] + .8654f * c[2], 0, 1)); } }
typedef struct { const Bake *b; float *out; } Unbend;
static void unbend(void *x, int i, int wk) { (void)wk; Unbend *S = x; const int N = S->b->N; const float *l = S->b->lut; const size_t step[3] = {(size_t)3 * N * N, (size_t)3 * N, 3};
  for (int j = 0; j < N; j++) for (int k = 0; k < N; k++) { size_t at = ((size_t)(i * N + j) * N + k) * 3; int q[3] = {i, j, k}; for (int c = 0; c < 3; c++, at++) { float d = 0; for (int a = 0; a < 3; a++) if (q[a] > 0 && q[a] < N - 1) d += l[at + step[a]] - 2 * l[at] + l[at - step[a]]; S->out[at] = cl(l[at] - d / 12, 0, 1); } } }
void nf_bake(const NFPhoto *p, int N, float gain[3], float *curve, float *lut) {
  if (gain) for (int c = 0; c < 3; c++) gain[c] = 1 / (fmaxf(p->rim[c], 1e-6f) * HEAD);
  if (curve) for (int i = 0; i < NR_T; i++) { double t = decd(i / 4096. > 1 ? 1 : i / 4096.), d = t > 1e-9 ? -log10(t) + D_LOW : 9; curve[i] = place(d); }
  if (lut) { paper_init_bounds(); Bake b = {p, N, lut}; nr_parallel(N, plane, &b); size_t n = (size_t)3 * N * N * N; float *was = malloc(n * sizeof(float)); if (!was) return; memcpy(was, lut, n * sizeof(float)); b.lut = was; Unbend z = {&b, lut}; nr_parallel(N, unbend, &z); free(was); }
}
