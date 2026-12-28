// Film Lab 2. See film.h and lrhost/docs/COLOUR-RESEARCH.md
#pragma GCC diagnostic ignored "-Wmissing-braces"
#include <stddef.h>
#include "film.h"
#include "film_data.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>
_Static_assert(sizeof(NFPhoto) == (NF_VALUES - 1) * 4, "nf_load and nf_save walk the sliders as one row");

#define TAU .12f
#define HEAD 1.25f                                            // room above the film edge, so bare light does not clip into the picture
#define D_LOW -.0969100130f                                   // -log10(HEAD)
#define D_HIGH 3.1f
#define OPAQUE 2.45f                                          // denser than any negative: the film holder
static const float LUMA[3] = {.2126f, .7152f, .0722f};
static inline float cl(float x, float a, float b) { return x < a ? a : x > b ? b : x; }
static int up(const void *a, const void *b) { float x = *(const float *)a, y = *(const float *)b; return (x > y) - (x < y); }
static float pct(float *v, int n, float q) { if (n < 1) return 0; qsort(v, (size_t)n, sizeof *v, up); float p = q * (n - 1); int i = (int)p; return i + 1 < n ? v[i] + (v[i + 1] - v[i]) * (p - i) : v[n - 1]; }

/* ---- the clear edge of the film ---- */
/* prof: brightness of the lines from the outside in. finds the first bright strip */
static int strip(const float *prof, int n, float level, int *s, int *e) {
  int lim = (int)(n * .22f), i = 0; while (i < lim && prof[i] <= level * .8f) i++;
  if (i >= lim) return 0;
  *s = i; while (i < lim && prof[i] > level * .8f) i++;
  *e = i; return i < lim;   // a film edge is a strip: it has to end. Even brightness all the way in is a flat part of the picture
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
  for (int side = 0; side < 4; side++) { // top, bottom, left, right
    int across = side < 2 ? W : H, deep = side < 2 ? H : W, a0 = (int)(across * .2f), a1 = (int)(across * .8f), k12 = (int)(deep * .12f);
    for (int d = 0; d < deep; d++) { int n = 0; for (int q = a0; q < a1; q++) { int x = side < 2 ? q : side == 2 ? d : W - 1 - d, y = side < 2 ? (side == 0 ? d : H - 1 - d) : q; line[n++] = g[y * W + x]; } prof[d] = pct(line, n, .6f); }
    float mx = 0; for (int d = 0; d < k12; d++) mx = fmaxf(mx, prof[d]);
    float level = lev; if (mx > lev * .45f) { memcpy(line, prof, sizeof(float) * k12); level = pct(line, k12, .98f); }
    if (!strip(prof, deep, level, &S[side], &E[side])) { int k = 0, lim = (int)(deep * .2f); while (k < lim && prof[k] < lev * .006f) k++; S[side] = -1; E[side] = k + (int)(deep * (k ? .02f : .035f)); continue; } // no strip: skip the black holder
    int s = S[side] + 3, e = E[side] - 3; if (e <= s) { s = S[side] + 1; e = E[side]; } if (e <= s) continue;
    for (int c = 0; c < 3; c++) { int n = 0, lim = (W + H) * 4, st = ((a1 - a0) * (e - s)) / lim + 1, k = 0; for (int d = s; d < e; d++) for (int q = a0; q < a1; q++, k++) { if (k % st) continue; int x = side < 2 ? q : side == 2 ? d : W - 1 - d, y = side < 2 ? (side == 0 ? d : H - 1 - d) : q; if (n < lim) line[n++] = a[3 * (y * W + x) + c]; } out->side[side][c] = pct(line, n, .5f); }
    out->has[side] = out->side[side][1] > 1e-5f && out->side[side][0] > 1e-5f && out->side[side][2] > 1e-5f; found += out->has[side];
  }
  out->rect[0] = (float)E[2] / W; out->rect[2] = 1 - (float)E[3] / W; out->rect[1] = (float)E[0] / H; out->rect[3] = 1 - (float)E[1] / H;
  out->sides = found; for (int c = 0; c < 3; c++) { float v[4]; int n = 0; for (int s = 0; s < 4; s++) if (out->has[s]) v[n++] = out->side[s][c]; out->rim[c] = n ? pct(v, n, .5f) : 0; }
  free(a); free(g); free(t); free(line); free(prof); free(smp); return found;
}
static void tone2(const float *v, float *r) { r[0] = log10f(v[0] / v[1]); r[1] = log10f(v[2] / v[1]); }
/* Bare light has no orange in it, so of the bright strips the film is the one with the least blue against red.
   The film's own colour hardly changes within a roll: the middle of those is the roll's, and strips near it are the real ones. */
#define EDGE_NEAR 15
int nf_roll_edge(NFEdge *e, int n) {
  float *a = malloc(sizeof(float) * (n * 4 + 4) * 3), *b, *r; if (!a) return 0; b = a + n * 4 + 4; r = b + n * 4 + 4; int m = 0, own = 0;
  for (int i = 0; i < n; i++) { float best = 9, q[2]; int k = -1; for (int s = 0; s < 4; s++) if (e[i].has[s]) { tone2(e[i].side[s], q); if (q[1] - q[0] < best) { best = q[1] - q[0]; k = s; } } if (k >= 0) { tone2(e[i].side[k], q); a[m] = q[0]; b[m++] = q[1]; } }
  if (!m) { free(a); return 0; }
  float ca, cb; { float *u = malloc(sizeof(float) * m); if (!u) { free(a); return 0; } memcpy(u, a, sizeof(float) * m); ca = pct(u, m, .5f); memcpy(u, b, sizeof(float) * m); cb = pct(u, m, .5f); free(u); }
  /* A strip in the shade of the holder reads too dark and in the wrong colour, so each photo's brightest strip counts. The orange of
     the film is the same along the whole film: it is the middle reading of the photos around, never one photo's own. */
  float *lv = r; int nl = 0; char *ok = calloc((size_t)n, 1); if (!ok) { free(a); return 0; } m = 0;
  for (int i = 0; i < n; i++) { float q[2], top = 0; int k = -1, c = 0; for (int s = 0; s < 4; s++) if (e[i].has[s]) { tone2(e[i].side[s], q); if (fabsf(q[0] - ca) < .03f && fabsf(q[1] - cb) < .05f) { c++; if (e[i].side[s][1] > top) { top = e[i].side[s][1]; k = s; } } }
    if (k >= 0) { tone2(e[i].side[k], q); a[i] = q[0]; b[i] = q[1]; e[i].rim[1] = top; e[i].sides = c; ok[i] = (char)c; own++; lv[nl++] = top; } }
  float g = nl ? pct(lv, nl, .5f) : 0; if (g > 0) for (int i = 0; i < n; i++) { float v[2][EDGE_NEAR]; int k = 0, near = 0; float lev[4]; for (int d = 0; d < n && k < EDGE_NEAR; d++) for (int z = d ? -1 : 1; z < 2 && k < EDGE_NEAR; z += 2) { int j = i + z * d; if (j < 0 || j >= n || !ok[j]) continue; v[0][k] = a[j]; v[1][k++] = b[j]; }
    float x = pct(v[0], k, .5f), y = pct(v[1], k, .5f), t = e[i].rim[1];
    if (!ok[i]) { /* no edge of its own: as bright as the edges of the two photos before and the two after it, those with two clear sides if there are any. Never darker than its own brightest part, if that is film: at the end of a strip it is bare light, which is not orange */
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
/* one photo that is nearly all one colour teaches the wrong grey: leave it out */
static int varied(const float *g, float *tmp) { float m[3]; for (int c = 0; c < 3; c++) { for (int i = 0; i < NF_GRID; i++) tmp[i] = g[3 * i + c]; m[c] = pct(tmp, NF_GRID, .5f); } int n = 0; for (int i = 0; i < NF_GRID; i++) n += fabsf(g[3 * i] - m[0]) < .035f && fabsf(g[3 * i + 1] - m[1]) < .035f && fabsf(g[3 * i + 2] - m[2]) < .035f; return n < .7f * NF_GRID; }
/* The grey line: red and blue densities bent onto green, one shape for the whole roll, plus one light colour per photo.
   Red and blue are judged together and robustly, so strong colours do not pull it. A photo's own light may move far along
   the way daylight itself changes (blue shade to evening sun) and only little across it (nothing natural is lit green).
   All photos weigh alike and their lights are centred on the middle ones, so one odd photo cannot bend the roll. */
static void line(const float *G, const int *idx, int n, const float *prior, float *axis, float *light) {
  static const double lam[3] = {.08, .02, .05}, U[2] = {.563, -.826}, ALONG = .025, ACROSS = .20;
  size_t N = (size_t)n * NF_GRID; memcpy(axis, prior, sizeof(float) * 6); memset(light, 0, sizeof(float) * 2 * n); if (!n) return;
  float *w = malloc(sizeof(float) * N * 4), *mem = malloc(sizeof(float) * n * 4); if (!w || !mem) { free(w); free(mem); return; }
  float *q = w + N, *S = w + 2 * N, *mass = mem, *tmp = mem + n, *mid = mem + 2 * n; double med = 0, th[2][3], sig = .2; for (int c = 0; c < 6; c++) th[c / 3][c % 3] = prior[c];
  for (int k = 0; k < n; k++) { const float *g = G + (size_t)idx[k] * 3 * NF_GRID; float *b = w + (size_t)k * NF_GRID, *s = S + (size_t)k * 2 * NF_GRID; double a = 0; for (int i = 0; i < NF_GRID; i++) { b[i] = bend(prior + 3, g[3 * i + 2], 0) - bend(prior, g[3 * i], 0); a += b[i]; s[2 * i] = sat1(g[3 * i]); s[2 * i + 1] = sat1(g[3 * i + 2]); } med += a / NF_GRID / n; }
  for (size_t i = 0; i < N; i++) w[i] = G[(size_t)idx[i / NF_GRID] * 3 * NF_GRID + i % NF_GRID * 3 + 1] > OPAQUE ? 0 : expf(-fmaxf(w[i] - (float)med, 0) / .1f) / NF_GRID;   // a big blue sky must not become the roll's grey
  double P00 = ALONG * U[0] * U[0] + ACROSS * U[1] * U[1], P01 = (ALONG - ACROSS) * U[0] * U[1], P11 = ALONG * U[1] * U[1] + ACROSS * U[0] * U[0];
  for (int it = 0; it < 30; it++) {
    for (int k = 0; k < n; k++) { const float *g = G + (size_t)idx[k] * 3 * NF_GRID, *s = S + (size_t)k * 2 * NF_GRID, *b = w + (size_t)k * NF_GRID; float *o = q + (size_t)k * NF_GRID; double h0 = P00, h1 = P11, b0 = 0, b1 = 0, m = 0;
      for (int i = 0; i < NF_GRID; i++) { double x = g[3 * i], y = g[3 * i + 1], z = g[3 * i + 2], r = y - th[0][0] * s[2 * i] - th[0][1] * x - th[0][2] * x * x, t = y - th[1][0] * s[2 * i + 1] - th[1][1] * z - th[1][2] * z * z, e = r - light[2 * k] * s[2 * i], f = t - light[2 * k + 1] * s[2 * i + 1], v = 1 + .5 * (e * e + f * f) / (sig * sig), a = b[i] / (v * sqrt(v));
        o[i] = (float)a; m += a; h0 += a * s[2 * i] * s[2 * i]; h1 += a * s[2 * i + 1] * s[2 * i + 1]; b0 += a * s[2 * i] * r; b1 += a * s[2 * i + 1] * t; }
      double det = h0 * h1 - P01 * P01; light[2 * k] = (float)((h1 * b0 - P01 * b1) / det); light[2 * k + 1] = (float)((h0 * b1 - P01 * b0) / det); mass[k] = (float)m; }
    for (int c = 0; c < 2; c++) { for (int k = 0; k < n; k++) mid[k] = light[2 * k + c]; float m = pct(mid, n, .5f); if (n >= 5) { int cut = n / 5; m = 0; for (int k = cut; k < n - cut; k++) m += mid[k]; m /= n - 2 * cut; } for (int k = 0; k < n; k++) light[2 * k + c] -= .5f * m; } // half: a roll shot all in one light must not have that light taken for the film
    memcpy(tmp, mass, sizeof(float) * n); double mm = pct(tmp, n, .5f), tot = 1e-9, A[2][3][4] = {{{0}}};
    for (int k = 0; k < n; k++) { const float *g = G + (size_t)idx[k] * 3 * NF_GRID, *s = S + (size_t)k * 2 * NF_GRID, *o = q + (size_t)k * NF_GRID; double cap = fmin(1, mm / fmax(mass[k], 1e-9)); tot += cap * mass[k];
      for (int i = 0; i < NF_GRID; i++) { double a = cap * o[i]; if (a <= 0) continue; for (int c = 0; c < 2; c++) { double x = g[3 * i + 2 * c], B[3] = {s[2 * i + c], x, x * x}, y = g[3 * i + 1] - light[2 * k + c] * s[2 * i + c]; for (int u = 0; u < 3; u++) { for (int v = 0; v < 3; v++) A[c][u][v] += a * B[u] * B[v]; A[c][u][3] += a * B[u] * y; } } } }
    int ok = 1; for (int c = 0; c < 2; c++) { for (int u = 0; u < 3; u++) { for (int v = 0; v < 4; v++) A[c][u][v] /= tot; A[c][u][u] += lam[u]; A[c][u][3] += lam[u] * prior[3 * c + u]; } if (!solve3(A[c])) { ok = 0; break; } for (int u = 0; u < 3; u++) th[c][u] = A[c][u][3]; }
    if (!ok) break; sig = fmax(.03, sig * .88); }
  for (int c = 0; c < 6; c++) axis[c] = (float)th[c / 3][c % 3];
  free(w); free(mem);
}
static float apart(const float *a, const float *b) { float s = 0; for (int k = 1; k <= 3; k++) for (int c = 0; c < 2; c++) s += fabsf(bend(a + 3 * c, .3f * k, 0) - bend(b + 3 * c, .3f * k, 0)); return s / 6; }
#define FEW 6
/* One to six photos cannot show the whole grey line. How much films, scanners and light really differ says how far to believe them: the most
   likely line and lights together. known: the line of the same film learned earlier from a whole roll; the photos then only correct it a little */
static void few(const float *G, const int *idx, int n, const NDFew *F, const float *known, float *axis, float *light) {
  enum { M = 6 + 2 * FEW }; float p[6]; double Pi[6][6] = {{0}}, th[M], sig = .2, med = 0; const double K = 50000. / NF_GRID;
  for (int i = 0; i < 6; i++) { p[i] = known ? known[i] : (float)F->mean[i]; for (int j = 0; j < 6; j++) Pi[i][j] = known ? (i == j) / (.03 * .03) : F->sure[6 * i + j]; }
  float (*blue)[NF_GRID] = malloc(sizeof(float) * NF_GRID * n); memcpy(axis, p, sizeof p); memset(light, 0, sizeof(float) * 2 * n); if (!blue) return;
  for (int k = 0; k < n; k++) { const float *g = G + (size_t)idx[k] * 3 * NF_GRID; for (int i = 0; i < NF_GRID; i++) { blue[k][i] = bend(p + 3, g[3 * i + 2], 0) - bend(p, g[3 * i], 0); med += blue[k][i] / NF_GRID / n; } }
  for (int i = 0; i < M; i++) th[i] = i < 6 ? p[i] : 0;
  int N = 6 + 2 * n; for (int it = 0; it < 30; it++) { double A[M][M + 1]; memset(A, 0, sizeof A); for (int i = 0; i < 6; i++) for (int j = 0; j < 6; j++) { A[i][j] = Pi[i][j]; A[i][N] += Pi[i][j] * p[j]; }
    for (int k = 0; k < n; k++) { const float *g = G + (size_t)idx[k] * 3 * NF_GRID; for (int i = 0; i < NF_GRID; i++) { if (g[3 * i + 1] > OPAQUE) continue; double B[2][4], e[2], y = g[3 * i + 1], q = 0; for (int c = 0; c < 2; c++) { double x = g[3 * i + 2 * c]; B[c][0] = B[c][3] = sat1((float)x); B[c][1] = x; B[c][2] = x * x; e[c] = y - th[3 * c] * B[c][0] - th[3 * c + 1] * x - th[3 * c + 2] * x * x - th[6 + 2 * k + c] * B[c][3]; q += e[c] * e[c]; }
        q = 1 + .5 * q / (sig * sig); q = K * exp(-fmax(blue[k][i] - med, 0) / .1) / (q * sqrt(q));
        for (int c = 0; c < 2; c++) { int at[4] = {3 * c, 3 * c + 1, 3 * c + 2, 6 + 2 * k + c}; for (int u = 0; u < 4; u++) { for (int v = 0; v < 4; v++) A[at[u]][at[v]] += q * B[c][u] * B[c][v]; A[at[u]][N] += q * B[c][u] * y; } } }
      for (int u = 0; u < 2; u++) for (int v = 0; v < 2; v++) A[6 + 2 * k + u][6 + 2 * k + v] += F->light[2 * u + v]; }
    for (int i = 0; i < N; i++) { double f = A[i][i]; if (!(f > 1e-9)) { free(blue); return; } for (int j = i; j <= N; j++) A[i][j] /= f; for (int k = 0; k < N; k++) if (k != i && (f = A[k][i]) != 0) for (int j = i; j <= N; j++) A[k][j] -= f * A[i][j]; }   // positive definite: no pivoting needed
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
    /* with few photos lean on what is known about the film */ float t = m >= 8 ? 1 : m / 8.f; const float *p = ND_MODEL[cam][fam].axis; for (int i = 0; i < 6; i++) R->axis[i] = p[i] + t * (R->axis[i] - p[i]); for (int i = 0; i < m; i++) { light[2 * idx[i]] = lt[2 * i]; light[2 * idx[i] + 1] = lt[2 * i + 1]; } }
  R->model = cam * 3 + fam; free(idx); free(lt);
}

/* ---- one photo ---- */
static inline float table(const NDModel *m, float x) { // density -> light, straight in the logarithm
  const float *X = m->x, *Y = m->y; if (x <= X[1]) return Y[1] * expf((x - X[1]) * 12); /* darker than any grey that was measured: fade out, no step */ if (x >= X[ND_TAB - 1]) return Y[ND_TAB - 1];
  int a = 1, b = ND_TAB - 1; while (b - a > 1) { int c = (a + b) / 2; if (X[c] <= x) a = c; else b = c; } float t = (x - X[a]) / (X[b] - X[a]); return expf(logf(Y[a]) + t * (logf(Y[b]) - logf(Y[a])));
}
static void feat(const float *X, float m, float *f) { float x = (X[0] - m) / .2f, y = (X[2] - m) / .2f, a = (m - .6f) / .5f, k = .2f * 9 / fmaxf(hypotf(x, y) * .2f, 1.8f); x *= k > 1 ? 1 : k; y *= k > 1 ? 1 : k;   // far outside what was learned: hold, do not run away
  f[0] = x; f[1] = y; f[2] = x * a; f[3] = y * a; f[4] = x * a * a; f[5] = y * a * a; f[6] = x * x; f[7] = y * y; f[8] = x * y; f[9] = x * x * a; f[10] = y * y * a; f[11] = x * y * a; f[12] = x * x * x; f[13] = y * y * y; f[14] = x * x * y; f[15] = x * y * y; }
static void straight(const NFPhoto *p, const float *d, float *X) { float s = p->lightAmount; X[0] = bend(p->axis, d[0], p->light[0] * s); X[1] = d[1]; X[2] = bend(p->axis + 3, d[2], p->light[1] * s); }
void nf_grey(NFPhoto *p, const float d[3]) { // the user says: this is grey. That settles the light of the photo
  for (int c = 0; c < 2; c++) p->light[c] = cl((d[1] - bend(p->axis + 3 * c, d[2 * c], 0)) / fmaxf(sat1(d[2 * c]), .05f), -.6f, .6f); p->lightAmount = 1; p->warmth = p->tint = 0; }
static const NDModel *model(const NFPhoto *p) { int m = p->model < 0 || p->model > 5 ? 0 : p->model; return &ND_MODEL[m / 3][m % 3]; }
void nf_expose(const float *g, NFPhoto *p) { float v[NF_GRID]; int n = 0; for (int i = 0; i < NF_GRID; i++) { float X[3]; if (g[3 * i + 1] > OPAQUE) continue; if (p->bw) X[0] = X[1] = X[2] = g[3 * i + 1]; else straight(p, g + 3 * i, X); v[n++] = (X[0] + X[1] + X[2]) / 3; }
  if (!n) { p->pivot = .6f; p->range = 1; return; }
  float hi = pct(v, n, .985f), md = pct(v, n, .5f), lo = pct(v, n, .015f), r = fmaxf(hi - lo, .12f), f = cl(1.05f / r, .80f, 1); /* a flat scene stays flat, only a very wide one is pressed a little */ p->range = f; p->pivot = .6f * md + .4f * (hi - .33f / f) - .06f / f;
  float dark = fmaxf(fmaxf(lo, 0) + .27f / f, .37f / f), room = hi - .24f / f; if (dark > room) dark = room; if (p->pivot < dark) p->pivot = dark; } // a thin negative must not be printed so light that its shadows turn grey, least of all where the film got no light
static float soft(float x, float n) { static const float A = .82f / .18f; x = x > 0 ? x : 0; float q = powf(x, n), k = powf(.18f, n) * A; return q / (q + k); }
static void gamut(float *o) { float Y = fmaxf(o[0] * LUMA[0] + o[1] * LUMA[1] + o[2] * LUMA[2], 1e-6f), m = fminf(o[0], fminf(o[1], o[2])); if (m < 0) { float f = Y / fmaxf(Y - m, 1e-6f); for (int c = 0; c < 3; c++) o[c] = Y + (o[c] - Y) * f; } }
static float bump(float h, float c, float w) { float d = fabsf(h - c); if (d > (float)M_PI) d = 2 * (float)M_PI - d; d /= w; return d >= 1 ? 0 : (1 - d * d) * (1 - d * d); }
/* the natural-colour sliders work in Oklab, where turning a hue does not change how bright it looks */
static void natural(const NFPhoto *p, float *o) {
  if (p->saturation == 0 && p->skies == 0 && p->stone == 0 && p->leaves == 0) return;
  float r = fmaxf(o[0], 0), g = fmaxf(o[1], 0), b = fmaxf(o[2], 0), l = cbrtf(.4122214708f * r + .5363325363f * g + .0514459929f * b), m = cbrtf(.2119034982f * r + .6806995451f * g + .1073969566f * b), s = cbrtf(.0883024619f * r + .2817188376f * g + .6299787005f * b);
  float L = .2104542553f * l + .7936177850f * m - .0040720468f * s, a = 1.9779984951f * l - 2.4285922050f * m + .4505937099f * s, B = .0259040371f * l + .7827717662f * m - .8086757660f * s, C = hypotf(a, B), h = atan2f(B, a), z = cl(C / .03f, 0, 1);
  float sk = bump(h, -2.05f, .95f) * z, st = bump(h, .95f, .75f) * z, lf = bump(h, 2.15f, .7f) * z, turn = .30f * p->skies * sk + .28f * p->stone * st, k = 1 + p->saturation;
  k *= 1 + .5f * fabsf(p->skies) * sk * (p->skies > 0 ? 1 : 0) + .7f * p->leaves * lf; C *= fmaxf(k, 0); h += turn; a = C * cosf(h); B = C * sinf(h); L -= .03f * fmaxf(p->skies, 0) * sk;
  l = L + .3963377774f * a + .2158037573f * B; m = L - .1055613458f * a - .0638541728f * B; s = L - .0894841775f * a - 1.2914855480f * B; l *= l * l; m *= m * m; s *= s * s;
  o[0] = 4.0767416621f * l - 3.3077115913f * m + .2309699292f * s; o[1] = -1.2684380046f * l + 2.6097574011f * m - .3413193965f * s; o[2] = -.0041960863f * l - .7034186147f * m + 1.7076147010f * s; gamut(o);
}
static float exp10_(float x) { return expf(2.302585093f * x); }
void nf_colour(const NFPhoto *p, const float d[3], float o[3]) {
  const NDModel *M = model(p); float X[3]; if (p->bw) { float g = .3f * d[0] + .6f * d[1] + .1f * d[2]; X[0] = X[1] = X[2] = g; } else straight(p, d, X);
  float I = (X[0] + X[1] + X[2]) / 3, u = p->range * (I - p->pivot), z;    // u: brightness around the middle of the print, in density. The plain average of the layers: the tables were made for that
  z = tanhf(u / .35f); u += .11f * p->contrast * z * (1 - .25f * z * z) + .10f * p->highlights * fmaxf(z, 0) * fmaxf(z, 0) + .12f * p->shadows * fmaxf(-z, 0) * fmaxf(-z, 0) * (1 + .5f * fmaxf(-z, 0)) ;
  float dark = cl(.5f - .5f * z, 0, 1), lite = 1 - dark, wr = p->warmth + 1.2f * p->shadowWarmth * dark * dark + 1.2f * p->highlightWarmth * lite * lite, tint = p->tint + 1.2f * p->shadowTint * dark * dark + 1.2f * p->highlightTint * lite * lite, g = M->y[ND_TAB - 1] > 0 ? .602f / 1.9f : .3f; u += p->exposure * g * .5f;
  /* warmth and tint are filters in the enlarger: they add density, so greys shift evenly at every brightness */
  if (!p->bw) { X[0] += .045f * wr + .02f * tint; X[1] -= .04f * tint; X[2] += -.06f * wr + .02f * tint; }
  float m = (X[0] + X[1] + X[2]) / 3, f[NF_FEAT]; feat(X, m, f); if (p->bw) memset(f, 0, sizeof f);
  float mix = p->look == NF_LOOK_ACCURATE ? 1 : cl(p->lookLess, 0, 1), plain[3];
  if (mix > 0) { float Lm = table(M, u + .55f) / table(M, .55f) * .18f; for (int c = 0; c < 3; c++) { float q = 1; for (int k = 0; k < NF_FEAT; k++) q += f[k] * M->M[k][c]; q = fmaxf(q, 0); o[c] = Lm * q * q * q; }
    gamut(o); float n = 1.45f, Y = fmaxf(o[0] * LUMA[0] + o[1] * LUMA[1] + o[2] * LUMA[2], 1e-6f), y = soft(Y, n), hp[3], mx = 0; for (int c = 0; c < 3; c++) { hp[c] = o[c] * y / Y; mx = fmaxf(mx, hp[c]); } if (mx > 1) { float t = cl((1 - y) / fmaxf(mx - y, 1e-6f), 0, 1); for (int c = 0; c < 3; c++) hp[c] = y + (hp[c] - y) * t; } for (int c = 0; c < 3; c++) o[c] = plain[c] = .6f * hp[c] + .4f * soft(o[c], n); }
  if (mix < 1) { const NDPaper *q = &ND_PAPER[p->look == NF_LOOK_FUJI]; float D[3]; int fam = (p->model < 0 ? 0 : p->model) % 3;
    /* greys are printed neutral, as a lab does by calibrating its printer; colours then go through the paper's own three curves */
    float g0 = cl((-u * q->slope * .78f + 1.3f) / 2.6f * (ND_H - 1), 0, ND_H - 1.001f); int gi = (int)g0; g0 -= gi;
    for (int c = 0; c < 3; c++) { float H = q->cal[gi][c] + (q->cal[gi + 1][c] - q->cal[gi][c]) * g0; for (int k = 0; k < NF_FEAT; k++) H += .78f * f[k] * q->P[fam][k][c]; float x = cl((H + 2.2f) / 4.4f * (ND_C - 1), 0, ND_C - 1.001f); int i = (int)x; D[c] = q->cur[i][c] + (q->cur[i + 1][c] - q->cur[i][c]) * (x - i); }
    o[0] = o[1] = o[2] = 0; for (int i = 0; i < ND_WL; i++) { float T = expf(-2.302585093f * (q->dye[i][0] * D[0] + q->dye[i][1] * D[1] + q->dye[i][2] * D[2])); for (int c = 0; c < 3; c++) o[c] += T * q->rgb[i][c]; } for (int c = 0; c < 3; c++) o[c] /= q->white; gamut(o); if (mix > 0) for (int c = 0; c < 3; c++) o[c] += mix * (plain[c] - o[c]); }
  if (!p->bw) natural(p, o); else if (wr != 0 || tint != 0) { // toning: the silver changes colour, the bare paper stays white and nothing gets lighter or darker
    float Y = o[0] * LUMA[0] + o[1] * LUMA[1] + o[2] * LUMA[2], a = 1.8f * (1 - Y * Y), t[3] = {exp10_(a * (.045f * wr + .02f * tint)), exp10_(-a * .04f * tint), exp10_(a * (-.06f * wr + .02f * tint))}, y = t[0] * LUMA[0] + t[1] * LUMA[1] + t[2] * LUMA[2]; for (int c = 0; c < 3; c++) o[c] = Y * t[c] / y; }
  if (p->whites != 0) { float k = 1 + .3f * p->whites * (o[0] * LUMA[0] + o[1] * LUMA[1] + o[2] * LUMA[2]); for (int c = 0; c < 3; c++) o[c] *= k; } float bk = .02f * p->blacks; for (int c = 0; c < 3; c++) o[c] = cl(bk > 0 ? bk + o[c] * (1 - bk) : (o[c] + bk * (1 - o[c])) , 0, 1);
}
/* ---- ready-made styles, and taking the settings of another photo ---- */
typedef struct { const char *name; int look; float contrast, highlights, shadows, blacks, warmth, tint, shadowWarmth, highlightWarmth, saturation, lookLess, whites, shadowTint, highlightTint; } Style;
static const Style STYLE[2][NF_STYLES] = {{
  {"Natural", 0},
  {"Soft", 0, -.25f, -.3f, .3f, .1f, 0, 0, 0, 0, -.08f},
  {"Punchy", 0, .4f, .1f, 0, -.35f, 0, 0, 0, 0, .2f},
  {"Matte", 0, -.1f, -.2f, .15f, .9f, .05f, 0, -.1f, .1f, -.15f, 0, -.5f},
  {"Cinema", 1, .15f, -.25f, .1f, .2f, 0, 0, -.5f, .4f, -.1f, .3f, -.15f, -.2f, 0},
  {"Golden", 1, 0, -.1f, .15f, 0, .3f, .05f, .1f, .35f, .08f, .4f},
  {"Airy", 2, -.3f, .1f, .5f, .3f, -.05f, 0, -.15f, 0, -.1f, .4f, .1f}}, {
  {"Natural", 0},
  {"Soft", 0, -.35f, -.3f, .3f, .2f},
  {"Hard", 0, .7f, .1f, -.15f, -.5f},
  {"Matte", 0, -.1f, -.2f, .15f, .9f, 0, 0, 0, 0, 0, 0, -.5f},
  {"Sepia", 0, 0, 0, .1f, .2f, .9f, .1f, 0, .5f, 0, 0, -.15f},
  {"Selenium", 0, .15f, 0, 0, -.2f, 0, .2f, -.15f, 0, 0, 0, 0, .4f},
  {"Cold", 0, .1f, 0, .1f, 0, -.7f, -.25f, -.6f, -.3f}}};
const char *nf_style_name(int bw, int i) { return i < 0 || i >= NF_STYLES ? NULL : STYLE[!!bw][i].name; }
void nf_style(NFPhoto *p, int i) { if (i < 0 || i >= NF_STYLES) return; const Style *s = &STYLE[!!p->bw][i]; float light = p->lightAmount, detail = p->detail; NFPhoto q = *p; q.contrast = q.highlights = q.shadows = q.blacks = q.warmth = q.tint = 0; memset(&q.shadowWarmth, 0, sizeof q - offsetof(NFPhoto, shadowWarmth)); q.lightAmount = light; q.detail = detail;
  q.look = s->look; q.contrast = s->contrast; q.highlights = s->highlights; q.shadows = s->shadows; q.blacks = s->blacks; q.warmth = s->warmth; q.tint = s->tint; q.shadowWarmth = s->shadowWarmth; q.highlightWarmth = s->highlightWarmth; q.saturation = s->saturation; q.lookLess = s->lookLess; q.whites = s->whites; q.shadowTint = s->shadowTint; q.highlightTint = s->highlightTint; *p = q; }
int nf_match(NFPhoto *p, const NFPhoto *from) { int same = p->model == from->model && !memcmp(p->axis, from->axis, sizeof p->axis); NFPhoto q = *from; memcpy(q.rim, p->rim, sizeof q.rim); memcpy(q.axis, p->axis, sizeof q.axis); q.model = p->model;
  if (!same) { q.light[0] = p->light[0]; q.light[1] = p->light[1]; q.pivot = p->pivot; q.range = p->range; } *p = q; return same; }
int nf_load(const double *v, int n, NFPhoto *p) {
  memset(p, 0, sizeof *p); if (!v || (n != NF_FIRST && n != NF_VALUES) || v[0] != 1) return 0; for (int i = 0; i < n; i++) if (!(fabs(v[i]) < 1e6)) return 0;
  // An invalid family index can crash the film label in the Swift UI. Reject corrupt
  // synced records here so the older curves still work. Keep Film.kt in sync.
  if (v[12] < 0 || v[12] > 5 || v[12] != (int)v[12] ||
      v[13] < 0 || v[13] >= NF_LOOKS || v[13] != (int)v[13] ||
      (v[14] != 0 && v[14] != 1) || fabs(v[15]) >= 20 || v[17] <= .1 || v[17] >= 10) return 0;
  for (int i = 0; i < 3; i++) p->rim[i] = (float)v[1 + i]; for (int i = 0; i < 6; i++) p->axis[i] = (float)v[4 + i]; p->light[0] = (float)v[10]; p->light[1] = (float)v[11];
  p->model = (int)v[12]; p->look = (int)v[13]; p->bw = (int)v[14]; float *f = &p->exposure; for (int i = 15; i < n; i++) f[i - 15] = (float)v[i]; return p->rim[0] > 0 && p->rim[1] > 0 && p->rim[2] > 0;
}
void nf_save(const NFPhoto *p, double *v) {
  v[0] = 1; for (int i = 0; i < 3; i++) v[1 + i] = p->rim[i]; for (int i = 0; i < 6; i++) v[4 + i] = p->axis[i]; v[10] = p->light[0]; v[11] = p->light[1];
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
#define SHORT 12                                             // fewer photos than this are not a film of their own
#define OTHER .02f                                           // a film edge this much different (as log ratio) is another film, or another light behind it
/* how much the colour of the film edge differs between the photos before i and the photos from i on */
static float jump(const float *t, const char *ok, int lo, int hi, int i) { float v[2][2][NEAR]; int k[2] = {0, 0}; for (int j = i - 1; j >= lo && k[0] < NEAR; j--) if (ok[j]) { v[0][0][k[0]] = t[2 * j]; v[0][1][k[0]++] = t[2 * j + 1]; } for (int j = i; j < hi && k[1] < NEAR; j++) if (ok[j]) { v[1][0][k[1]] = t[2 * j]; v[1][1][k[1]++] = t[2 * j + 1]; }
  if (k[0] < 4 || k[1] < 4) return 0; float d = 0; for (int c = 0; c < 2; c++) d = fmaxf(d, fabsf(pct(v[0][c], k[0], .5f) - pct(v[1][c], k[1], .5f))); return d; }
/* the film most like this one, by camera and by the colour of its edge. The same film in the same light behind it stays within SAME */
#define SAME .012f
static const NFPhoto *seen(const float *rim, int cam, const NFPhoto *known, int nk) { float a[2], b[2], best = SAME; const NFPhoto *f = NULL; tone2(rim, a); for (int i = 0; i < nk; i++) if (known[i].model / 3 == cam && !known[i].bw && known[i].rim[1] > 0) { tone2(known[i].rim, b); float d = fmaxf(fabsf(a[0] - b[0]), fabsf(a[1] - b[1])); if (d < best) { best = d; f = known + i; } } return f; }
static void one_film(const NFScan *s, int cam, int n, const NFPhoto *known, int nk, NFPhoto *out) {
  NFEdge *e = malloc(sizeof *e * n); float *g = malloc(sizeof(float) * n * NF_GRID * 3), *l = malloc(sizeof(float) * 2 * n); NFRoll R = {.model = 3 * cam}; if (!e || !g || !l) { free(e); free(g); free(l); return; }
  for (int i = 0; i < n; i++) e[i] = s[i].edge;
  int own = nf_roll_edge(e, n); if (!own) for (int i = 0; i < n; i++) { float v[NF_GRID]; for (int c = 0; c < 3; c++) { for (int k = 0; k < NF_GRID; k++) v[k] = s[i].grid[3 * k + c]; e[i].rim[c] = powf(10, .03f - pct(v, NF_GRID, .004f)); } } // no edge anywhere: the clearest part of the picture has to do
  for (int i = 0; i < n; i++) for (int k = 0; k < NF_GRID * 3; k++) g[(size_t)i * NF_GRID * 3 + k] = s[i].grid[k] + log10f(fmaxf(e[i].rim[k % 3], 1e-9f));
  nf_roll_known(g, NULL, n, own ? seen(e[n / 2].rim, cam, known, nk) : NULL, &R, l);
  for (int i = 0; i < n; i++) { NFPhoto *p = out + i; memcpy(p->rim, e[i].rim, sizeof p->rim); memcpy(p->axis, R.axis, sizeof p->axis); p->light[0] = l[2 * i]; p->light[1] = l[2 * i + 1]; p->model = R.model; p->lightAmount = .5f; nf_expose(g + (size_t)i * NF_GRID * 3, p); }
  free(e); free(g); free(l);
}
int nf_film(const NFScan *s, const int *cam, int n, NFPhoto *out, int *film) { return nf_film_known(s, cam, n, NULL, 0, out, film); }
int nf_film_known(const NFScan *s, const int *cam, int n, const NFPhoto *known, int nk, NFPhoto *out, int *film) {
  float *t = calloc((size_t)n * 2 + 2, sizeof(float)); char *ok = calloc((size_t)n + 1, 1); if (!t || !ok) { free(t); free(ok); return 0; } int films = 0;
  memset(out, 0, sizeof *out * n); for (int i = 0; i < n; i++) { ok[i] = (char)mask(&s[i].edge, t + 2 * i); out[i].range = 1; }
  int *cut = malloc(sizeof(int) * (n + 1)); float *v = malloc(sizeof(float) * (n + 1)); if (!cut || !v) { free(t); free(ok); free(cut); free(v); return 0; }
  for (int a = 0; a < n;) { int end = a + 1; while (end < n && (cam ? cam[end] == cam[a] : 1)) end++;
    int m = 0; cut[m++] = a; for (int i = a + 4; i + 4 <= end; i++) { float d = jump(t, ok, cut[m - 1], end, i); if (d < OTHER) continue; int at = i; for (int j = i + 1; j < end && j < i + NEAR; j++) { float f = jump(t, ok, cut[m - 1], end, j); if (f > d) { d = f; at = j; } } cut[m++] = at; i = at + 3; }
    cut[m] = end; // then join pieces that turn out alike, and pieces too short to be a film
    while (m > 1) { float best = 9; int bi = -1; for (int i = 0; i + 1 < m; i++) { float d = 0, mid[2]; for (int c = 0; c < 2; c++) { for (int q = 0; q < 2; q++) { int k = 0; for (int j = cut[i + q]; j < cut[i + q + 1]; j++) if (ok[j]) v[k++] = t[2 * j + c]; mid[q] = pct(v, k, .5f); } d = fmaxf(d, fabsf(mid[0] - mid[1])); }
        int shortest = cut[i + 1] - cut[i] < cut[i + 2] - cut[i + 1] ? cut[i + 1] - cut[i] : cut[i + 2] - cut[i + 1]; if (shortest < SHORT) d *= .001f; if (d < best) { best = d; bi = i; } }
      if (best >= 1.4f * OTHER) break; memmove(cut + bi + 1, cut + bi + 2, sizeof(int) * (m - bi - 1)); m--; }
    /* the change was found from groups of photos: now find the very photo where the new film starts */
    for (int i = 1; i < m; i++) { float mid[2][2]; for (int q = 0; q < 2; q++) for (int c = 0; c < 2; c++) { int k = 0; for (int j = cut[i - 1 + q]; j < cut[i + q]; j++) if (ok[j]) v[k++] = t[2 * j + c]; mid[q][c] = pct(v, k, .5f); }
      int lo = cut[i] - NEAR > cut[i - 1] + 1 ? cut[i] - NEAR : cut[i - 1] + 1, hi = cut[i] + NEAR < cut[i + 1] - 1 ? cut[i] + NEAR : cut[i + 1] - 1, at = cut[i]; float sum = 0, best = 1e9f;
      for (int j = lo; j <= hi; j++) { if (sum < best - 1e-6f) { best = sum; at = j; } if (ok[j]) sum += fminf(hypotf(t[2 * j] - mid[0][0], t[2 * j + 1] - mid[0][1]), .1f) - fminf(hypotf(t[2 * j] - mid[1][0], t[2 * j + 1] - mid[1][1]), .1f); } cut[i] = at; }
    for (int i = 0; i < m; i++) { one_film(s + cut[i], cam ? cam[a] == 1 : 0, cut[i + 1] - cut[i], known, nk, out + cut[i]); if (film) for (int j = cut[i]; j < cut[i + 1]; j++) film[j] = films; films++; }
    a = end; }
  free(cut); free(v);
  free(t); free(ok); return films;
}
static float encd(float x) { return x <= .0031308f ? 12.92f * x : 1.055f * powf(x, 1 / 2.4f) - .055f; }
static double decd(double x) { return x <= .04045 ? x / 12.92 : pow((x + .055) / 1.055, 2.4); }
/* density <-> place in the table. Nearly all of a negative lies under D_KNEE, so most of the table is spent there */
#define D_KNEE 1.8f
#define T_KNEE .9375f                                     // 15/16: lands on a table point for N = 17, 33, 49 and 97, so the bend costs nothing
static float place(double d) { return cl((float)(d < D_KNEE ? (d - D_LOW) / (D_KNEE - D_LOW) * T_KNEE : T_KNEE + (d - D_KNEE) / (D_HIGH - D_KNEE) * (1 - T_KNEE)), 0, 1); }
static float unplace(float t) { return t < T_KNEE ? D_LOW + t / T_KNEE * (D_KNEE - D_LOW) : D_KNEE + (t - T_KNEE) / (1 - T_KNEE) * (D_HIGH - D_KNEE); }
typedef struct { const NFPhoto *p; int N; float *lut; } Bake;
static void plane(void *x, int i, int wk) { (void)wk; Bake *b = x; int N = b->N; float *o = b->lut + (size_t)3 * i * N * N, s = 1.f / (N - 1), c[3];
  for (int j = 0; j < N; j++) for (int k = 0; k < N; k++, o += 3) { float d[3] = {unplace(s * i), unplace(s * j), unplace(s * k)}; nf_colour(b->p, d, c); // sRGB light -> ProPhoto, encoded
    o[0] = encd(cl(.5293f * c[0] + .3301f * c[1] + .1406f * c[2], 0, 1)); o[1] = encd(cl(.0983f * c[0] + .8734f * c[1] + .0283f * c[2], 0, 1)); o[2] = encd(cl(.0169f * c[0] + .1177f * c[1] + .8654f * c[2], 0, 1)); } }
/* Straight lines between the steps always miss a curve on the same side, by a twelfth of its second difference on average. Taking that off beforehand nearly halves the error, for nothing */
typedef struct { const Bake *b; float *out; } Unbend;
static void unbend(void *x, int i, int wk) { (void)wk; Unbend *S = x; const int N = S->b->N; const float *l = S->b->lut; const size_t step[3] = {(size_t)3 * N * N, (size_t)3 * N, 3};
  for (int j = 0; j < N; j++) for (int k = 0; k < N; k++) { size_t at = ((size_t)(i * N + j) * N + k) * 3; int q[3] = {i, j, k}; for (int c = 0; c < 3; c++, at++) { float d = 0; for (int a = 0; a < 3; a++) if (q[a] > 0 && q[a] < N - 1) d += l[at + step[a]] - 2 * l[at] + l[at - step[a]]; S->out[at] = cl(l[at] - d / 12, 0, 1); } } }
void nf_bake(const NFPhoto *p, int N, float gain[3], float *curve, float *lut) {
  if (gain) for (int c = 0; c < 3; c++) gain[c] = 1 / (fmaxf(p->rim[c], 1e-6f) * HEAD);
  if (curve) for (int i = 0; i < NR_T; i++) { double t = decd(i / 4096. > 1 ? 1 : i / 4096.), d = t > 1e-9 ? -log10(t) + D_LOW : 9; curve[i] = place(d); }
  if (lut) { Bake b = {p, N, lut}; nr_parallel(N, plane, &b); size_t n = (size_t)3 * N * N * N; float *was = malloc(n * sizeof(float)); if (!was) return; memcpy(was, lut, n * sizeof(float)); b.lut = was; Unbend z = {&b, lut}; nr_parallel(N, unbend, &z); free(was); }
}
