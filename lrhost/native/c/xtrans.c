// Full colour from Fujifilm's X-Trans sensors: Frank Markesteijn's algorithm (as in dcraw and LibRaw), worked through in small tiles
// (a derived work, under LibRaw's LGPL 2.1, see licenses/)
// that stay in the processor's cache, one plane per colour so that several pixels are done at once, and without tiles changing each other's input.
#include "native.h"
#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#define OUT 6                       // sensor values needed around a tile
#define CW 240                      // finished pixels per tile; all sizes are multiples of 6, so the pattern is the same in every tile
#define CH 96
#define MAXM 18
#define TW (CW + 2 * (MAXM + OUT))
#define TH (CH + 2 * (MAXM + OUT))
#define N (TW * TH)
#define R restrict
typedef struct { uint16_t v[N], lo[N], hi[N], p[8][3][N]; float lab[3][N], drv[8][N], least[N]; uint8_t homo[8][N], sum[8][N], tmp[N]; } Tile;
typedef struct { const uint16_t *raw; int pitch, w, h; float black[6][6], mul[3]; int col[6][6], sr, sc, hex[3][3][8]; float cam[3][3]; int passes, m; uint16_t *out; Tile *t[16]; volatile int bad; } X;
static float cube[65536]; static pthread_once_t once = PTHREAD_ONCE_INIT;
static void init(void) { for (int i = 0; i < 65536; i++) { double r = i / 65535.; cube[i] = (float)(r > 0.008856 ? cbrt(r) : 7.787 * r + 16 / 116.); } }
static inline int lim(int x, int a, int b) { return x < a ? a : x > b ? b : x; }
static inline int clip(int x) { return lim(x, 0, 65535); }
static inline int within(int x, int n) { return x < 0 ? x + (5 - x) / 6 * 6 : x >= n ? x - (x - n + 6) / 6 * 6 : x; }   // outside the sensor: the nearest place with the same colour
static void lab(const X *x, uint16_t *const p[3], float *R L, float *R A, float *R B, int n) {
  const uint16_t *R r = p[0], *R g = p[1], *R b = p[2]; int k[3][TW]; const float (*m)[3] = x->cam;
  for (int c = 0; c < 3; c++) { int *R o = k[c]; float m0 = m[c][0], m1 = m[c][1], m2 = m[c][2]; for (int i = 0; i < n; i++) { float f = .5f + m0 * r[i] + m1 * g[i] + m2 * b[i]; f = f < 0 ? 0 : f; o[i] = (int)(f > 65535 ? 65535 : f); } }
  float f[3][TW]; for (int c = 0; c < 3; c++) for (int i = 0; i < n; i++) f[c][i] = cube[k[c][i]];
  for (int i = 0; i < n; i++) { L[i] = 64 * (116 * f[1][i] - 16); A[i] = 64 * 500 * (f[0][i] - f[1][i]); B[i] = 64 * 200 * (f[1][i] - f[2][i]); } }
static void slope(const float *R L, const float *R A, const float *R B, int f, float *R o, int n) {
  for (int i = 0; i < n; i++) { float g = 2 * L[i] - L[i + f] - L[i - f], a = 2 * A[i] - A[i + f] - A[i - f] + g * (500.f / 232), b = 2 * B[i] - B[i + f] - B[i - f] - g * (500.f / 580); o[i] = g * g + a * a + b * b; } }
static void count(const float *R d, const float *R t, uint8_t *R o, int n) {
  for (int i = 0; i < n; i++) { int s = 0; float q = t[i]; for (int v = -TW; v <= TW; v += TW) s += (d[i + v - 1] <= q) + (d[i + v] <= q) + (d[i + v + 1] <= q); o[i] = (uint8_t)s; } }
/* colours of the pixels that have none yet, in planes p[0..3] */
static void spread(const X *x, uint16_t *(*p)[3], int a, int h, int w) { int sr = x->sr, sc = x->sc;
  /* red and blue where green stands alone */
  for (int r = a; r < h - a; r++) { if ((r + 3 - sr) % 3) continue; for (int c = (a - sc + 2) / 3 * 3 + sc; c < w - a; c += 3) { int i0 = r * TW + c, k = x->col[r % 6][(c + 1) % 6], color[3][6]; float diff[6] = {0};
    for (int i = 1, d = 0, pl = 0; d < 6; d++, i ^= TW ^ 1, k ^= 2) { uint16_t *G = p[pl][1]; for (int e = 0; e < 2; e++, k ^= 2) { uint16_t *K = p[pl][k]; int s = i << e, g = 2 * G[i0] - G[i0 + s] - G[i0 - s]; color[k][d] = g + K[i0 + s] + K[i0 - s]; if (d > 1) { float q = (float)G[i0 + s] - G[i0 - s] - K[i0 + s] + K[i0 - s]; diff[d] += q * q + (float)g * g; } }
      if (d > 1 && (d & 1) && diff[d - 1] < diff[d]) { color[0][d] = color[0][d - 1]; color[2][d] = color[2][d - 1]; }
      if (d < 2 || (d & 1)) { p[pl][0][i0] = (uint16_t)clip(color[0][d] / 2); p[pl][2][i0] = (uint16_t)clip(color[2][d] / 2); pl++; } } } }
  /* red for blue and the reverse */
  for (int d = 0; d < 4; d++) { const uint16_t *R G = p[d][1]; for (int r = a + 1; r < h - a - 1; r++) { int up = (r + 3 - sr) % 3 != 0, s = up ? TW : 1, t = up ? 3 : 3 * TW, sure = d > 1 || ((d ^ (up ? 0 : 1)) & 1);
    for (int c0 = 0; c0 < 6; c0++) { int f = 2 - x->col[r % 6][c0]; if (f == 1) continue; uint16_t *F = p[d][f]; int c = c0; while (c < a + 1) c += 6; for (; c < w - a - 1; c += 6) { int i = r * TW + c, g = G[i], e = s; if (!sure && abs(g - G[i + s]) + abs(g - G[i - s]) >= 2 * (abs(g - G[i + t]) + abs(g - G[i - t]))) e = t; F[i] = (uint16_t)clip((F[i + e] + F[i - e] + 2 * g - G[i + e] - G[i - e]) / 2); } } } }
  /* and both for the green squares */
  for (int d = 0; d < 4; d++) { const uint16_t *R G = p[d][1]; for (int r = a; r < h - a; r++) { if ((r + 3 - sr) % 3 == 0) continue; for (int c0 = 0; c0 < 3; c0++) { if ((c0 + 3 - sc) % 3 == 0) continue; int A = x->hex[r % 3][c0][2 * d], B = x->hex[r % 3][c0][2 * d + 1], first = c0; while (first < a) first += 3;
    for (int e = 0; e < 4; e += 2) { uint16_t *F = p[d][e]; if (A + B) for (int c = first; c < w - a; c += 3) { int i = r * TW + c; F[i] = (uint16_t)clip((3 * G[i] - 2 * G[i + A] - G[i + B] + 2 * F[i + A] + F[i + B]) / 3); } else for (int c = first; c < w - a; c += 3) { int i = r * TW + c; F[i] = (uint16_t)clip((2 * G[i] - G[i + A] - G[i + B] + F[i + A] + F[i + B]) / 2); } } } } } }
static void tile(void *ctx, int index, int worker) { X *x = ctx; if (!x->t[worker] && !(x->t[worker] = malloc(sizeof(Tile)))) { x->bad = 1; return; } Tile *t = x->t[worker]; int across = (x->w + CW - 1) / CW, X0 = index % across * CW, Y0 = index / across * CH, m = x->m, edge = m + OUT, cw = x->w - X0 < CW ? x->w - X0 : CW, ch = x->h - Y0 < CH ? x->h - Y0 : CH, w = cw + 2 * edge, h = ch + 2 * edge, nd = x->passes > 1 ? 8 : 4, sr = x->sr, sc = x->sc;
  uint16_t *p[8][3]; for (int d = 0; d < 8; d++) for (int c = 0; c < 3; c++) p[d][c] = t->p[d][c];
  /* sensor values, black taken off, white balance applied */
  for (int r = 0; r < h; r++) { const uint16_t *R in = x->raw + (size_t)within(Y0 - edge + r, x->h) * x->pitch; uint16_t *R o = t->v + r * TW; float b[6], k[6]; for (int c = 0; c < 6; c++) { b[c] = x->black[r % 6][c]; k[c] = x->mul[x->col[r % 6][c]]; } int from = X0 - edge, c = 0;
    for (; c < w && from + c < 0; c++) { float f = (in[within(from + c, x->w)] - b[c % 6]) * k[c % 6]; o[c] = (uint16_t)(f < 0 ? 0 : f > 65535 ? 65535 : f); } while (c % 6 && c < w) { float f = (in[within(from + c, x->w)] - b[c % 6]) * k[c % 6]; o[c++] = (uint16_t)(f < 0 ? 0 : f > 65535 ? 65535 : f); }
    for (; c + 6 <= w && from + c + 6 <= x->w; c += 6) for (int q = 0; q < 6; q++) { float f = (in[from + c + q] - b[q]) * k[q]; o[c + q] = (uint16_t)(int)(f < 0 ? 0 : f > 65535 ? 65535 : f); }
    for (; c < w; c++) { float f = (in[within(from + c, x->w)] - b[c % 6]) * k[c % 6]; o[c] = (uint16_t)(f < 0 ? 0 : f > 65535 ? 65535 : f); } }
  const uint16_t *R v = t->v; for (int d = 0; d < 4; d++) for (int c = 0; c < 3; c++) memcpy(p[d][c], v, (size_t)h * TW * 2);   // every plane holds its own colour's pixels; the others are replaced below
  /* green at red and blue pixels, in four directions, never outside the greens around it. Such pixels come in pairs, which share their limits */
  for (int r = OUT; r < h - OUT; r++) { int rr = (r + 3 - sr) % 3, flip = rr == 0; for (int c0 = 0; c0 < 3; c0++) { int cc = (c0 + 3 - sc) % 3; if ((rr == 0) == (cc == 0)) continue; const int *H = x->hex[r % 3][c0]; int back = rr == 0 ? cc == 2 ? 1 : 0 : rr == 2 ? TW : 0; const int *K = x->hex[(r - (back == TW)) % 3][(c0 - (back == 1) + 3) % 3]; int c = c0; while (c < OUT) c += 3; uint16_t *q[4]; for (int d = 0; d < 4; d++) q[d] = p[d ^ flip][1];
    int h0 = H[0], h1 = H[1], h2 = H[2], h3 = H[3], h4 = H[4], h5 = H[5];
    for (; c < w - OUT; c += 3) { int i = r * TW + c, j = i - back, lo = 65535, hi = 0; for (int e = 0; e < 6; e++) { int g = v[j + K[e]]; lo = g < lo ? g : lo; hi = g > hi ? g : hi; } t->lo[i] = (uint16_t)lo; t->hi[i] = (uint16_t)hi; int own = v[i];
      q[0][i] = (uint16_t)lim((174 * (v[i + h1] + v[i + h0]) - 46 * (v[i + 2 * h1] + v[i + 2 * h0])) >> 8, lo, hi); q[1][i] = (uint16_t)lim((223 * v[i + h3] + 33 * v[i + h2] + 92 * (own - v[i - h2])) >> 8, lo, hi);
      q[2][i] = (uint16_t)lim((164 * v[i + h4] + 92 * v[i - 2 * h4] + 33 * (2 * own - v[i + 3 * h4] - v[i - 3 * h4])) >> 8, lo, hi); q[3][i] = (uint16_t)lim((164 * v[i + h5] + 92 * v[i - 2 * h5] + 33 * (2 * own - v[i + 3 * h5] - v[i - 3 * h5])) >> 8, lo, hi); } } }
  spread(x, p, OUT + 2, h, w);
  for (int pass = 1; pass < x->passes; pass++) { uint16_t *(*u)[3] = p + 4; if (pass == 1) for (int d = 0; d < 4; d++) for (int c = 0; c < 3; c++) memcpy(u[d][c], p[d][c], (size_t)h * TW * 2);
    int a = OUT + 2; for (int r = a; r < h - a; r++) { int flip = (r + 3 - sr) % 3 == 0; for (int c0 = 0; c0 < 6; c0++) { int f = x->col[r % 6][c0]; if (f == 1) continue; for (int d = 3; d < 6; d++) { int e = x->hex[r % 3][c0 % 3][d]; uint16_t *G = u[(d - 2) ^ flip][1], *F = u[(d - 2) ^ flip][f]; int c = c0; while (c < a) c += 6; for (; c < w - a; c += 6) { int i = r * TW + c; G[i] = (uint16_t)lim((G[i - 2 * e] + 2 * G[i + e] - F[i - 2 * e] - 2 * F[i + e] + 3 * F[i]) / 3, t->lo[i], t->hi[i]); } } } }
    spread(x, u, OUT + 2, h, w); }
  /* which direction gives the calmest colours here? */
  static const int dir[4] = {1, TW, TW + 1, TW - 1}; int b = edge - 4;   // colours are used up to 4 pixels outside the finished part
  for (int d = 0; d < nd; d++) { for (int r = b; r < h - b; r++) { int i = r * TW + b; uint16_t *q[3] = {p[d][0] + i, p[d][1] + i, p[d][2] + i}; lab(x, q, t->lab[0] + i, t->lab[1] + i, t->lab[2] + i, w - 2 * b); }
    for (int r = b + 1; r < h - b - 1; r++) { int i = r * TW + b + 1; slope(t->lab[0] + i, t->lab[1] + i, t->lab[2] + i, dir[d & 3], t->drv[d] + i, w - 2 * b - 2); } }
  for (int r = b + 2; r < h - b - 2; r++) { int i = r * TW + b + 2, n = w - 2 * b - 4; float *R l = t->least + i; memcpy(l, t->drv[0] + i, n * 4u); for (int d = 1; d < nd; d++) { const float *R q = t->drv[d] + i; for (int k = 0; k < n; k++) l[k] = l[k] < q[k] ? l[k] : q[k]; } for (int k = 0; k < n; k++) l[k] *= 8; for (int d = 0; d < nd; d++) count(t->drv[d] + i, l, t->homo[d] + i, n); }
  for (int d = 0; d < nd; d++) { for (int r = b + 2; r < h - b - 2; r++) { const uint8_t *R s = t->homo[d] + r * TW + edge; uint8_t *R o = t->tmp + r * TW + edge; for (int k = 0; k < cw; k++) o[k] = (uint8_t)(s[k - 2] + s[k - 1] + s[k] + s[k + 1] + s[k + 2]); }
    for (int r = edge; r < h - edge; r++) { const uint8_t *R s = t->tmp + r * TW + edge; uint8_t *R o = t->sum[d] + r * TW + edge; for (int k = 0; k < cw; k++) o[k] = (uint8_t)(s[k - 2 * TW] + s[k - TW] + s[k] + s[k + TW] + s[k + 2 * TW]); } }
  /* the average of the best directions */
  for (int r = 0; r < ch; r++) { int i = (r + edge) * TW + edge; for (int d = 0; d < nd - 4; d++) { uint8_t *R s = t->sum[d] + i, *R u = t->sum[d + 4] + i; for (int k = 0; k < cw; k++) { uint8_t e = s[k], f = u[k]; s[k] = e < f ? 0 : e; u[k] = e > f ? 0 : f; } }
    uint8_t top[CW]; memcpy(top, t->sum[0] + i, cw); for (int d = 1; d < nd; d++) { const uint8_t *R s = t->sum[d] + i; for (int k = 0; k < cw; k++) top[k] = top[k] > s[k] ? top[k] : s[k]; } for (int k = 0; k < cw; k++) top[k] -= top[k] >> 3;
    uint32_t a[3][CW] = {{0}}, n[CW] = {0}; for (int d = 0; d < nd; d++) { const uint8_t *R s = t->sum[d] + i; uint32_t on[CW]; for (int k = 0; k < cw; k++) { on[k] = s[k] >= top[k] ? ~0u : 0; n[k] += on[k] & 1; } for (int c = 0; c < 3; c++) { const uint16_t *R q = p[d][c] + i; uint32_t *R s2 = a[c]; for (int k = 0; k < cw; k++) s2[k] += q[k] & on[k]; } }
    uint16_t *R o = x->out + ((size_t)(Y0 + r) * x->w + X0) * 4; for (int k = 0; k < cw; k++) { float inv = 1.f / (float)(int)n[k]; o[4 * k] = (uint16_t)(int)((float)(int)a[0][k] * inv); o[4 * k + 1] = (uint16_t)(int)((float)(int)a[1][k] * inv); o[4 * k + 2] = (uint16_t)(int)((float)(int)a[2][k] * inv); o[4 * k + 3] = 0; } } }
int nr_xtrans(const uint16_t *raw, int pitch, int w, int h, const unsigned char cfa[6][6], const unsigned black[6][6], const float mul[3], const float cam[3][3], int passes, uint16_t *out) {
  if (w < 48 || h < 48) return 0; int count[4] = {0}; for (int i = 0; i < 36; i++) count[cfa[i / 6][i % 6] & 3]++; if (count[0] != 8 || count[1] != 20 || count[2] != 8) return 0;
  pthread_once(&once, init); X x = {.raw = raw, .pitch = pitch, .w = w, .h = h, .passes = passes, .m = passes > 1 ? 18 : 12, .out = out, .sr = -1}; memcpy(x.cam, cam, sizeof x.cam);
  for (int r = 0; r < 6; r++) for (int c = 0; c < 6; c++) { x.col[r][c] = cfa[r][c]; x.black[r][c] = (float)black[r][c]; } memcpy(x.mul, mul, sizeof x.mul);
  /* the hexagon of greens around each red and blue pixel, and the reverse; and where a green stands alone */
  static const int orth[12] = {1, 0, 0, 1, -1, 0, 0, -1, 1, 0, 0, 1}, patt[2][16] = {{0, 1, 0, -1, 2, 0, -1, 0, 1, 1, 1, -1, 0, 0, 0, 0}, {0, 1, 0, -2, 1, 0, -2, 0, 1, 1, -2, -2, 1, -1, -1, 1}};
#define COL(r, c) cfa[((r) + 6) % 6][((c) + 6) % 6]
  for (int r = 0; r < 3; r++) for (int c = 0; c < 3; c++) for (int ng = 0, d = 0; d < 10; d += 2) { int g = COL(r, c) == 1; if (COL(r + orth[d], c + orth[d + 2]) == 1) ng = 0; else ng++; if (ng == 4) { x.sr = r; x.sc = c; } if (ng == g + 1) { for (int k = 0; k < 8; k++) { int v = orth[d] * patt[g][k * 2] + orth[d + 1] * patt[g][k * 2 + 1], q = orth[d + 2] * patt[g][k * 2] + orth[d + 3] * patt[g][k * 2 + 1]; x.hex[r][c][k ^ (g * 2 & d)] = q + v * TW; } } }
  if (x.sr < 0) return 0; for (int r = 0; r < 6; r++) for (int c = 0; c < 6; c++) if ((cfa[r][c] != 1) != (((r + 3 - x.sr) % 3 == 0) != ((c + 3 - x.sc) % 3 == 0))) return 0;   // not the usual pattern
  nr_parallel(((w + CW - 1) / CW) * ((h + CH - 1) / CH), tile, &x); for (int i = 0; i < 16; i++) free(x.t[i]); return !x.bad; }
