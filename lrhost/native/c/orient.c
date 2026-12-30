// See orient.h. The network is tinylens/image-orientation-small (DINOv2 ViT-S/14, Apache 2.0), its weights rounded to 8 bits a row by tools/orient_weights.py.
#include "orient.h"
#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
enum { S = 224, P = 14, G = 16, N = G * G + 1, D = 384, H = 6, HD = D / H, M = 4 * D, L = 12, PX = 3 * P * P, LANES = 16 /* outputs worked out together */ };
/// a weight matrix: out rows of in signed bytes, a scale for each row, and what is added
typedef struct { const int8_t *w; const float *scale, *bias; int in, out; } Mat;
typedef struct { const float *n1, *b1, *g1, *n2, *b2, *g2; Mat qkv, proj, f1, f2; } Block;
struct NOrient { Mat patch, head; const float *cls, *pos, *nw, *nb; Block b[L]; float gelu[4097]; int fast; };
enum { W8 = 8 }; typedef float V __attribute__((vector_size(W8 * 4), aligned(4)));

// ---- y = x W' + b, sixteen outputs and up to four rows at a time ----
#define KERNEL static inline __attribute__((always_inline))
KERNEL void unpack(const Mat *m, int o, float *p) {
  for (int k = 0; k < LANES; k++) { const int on = o + k < m->out; const int8_t *w = on ? m->w + (size_t)(o + k) * m->in : NULL; const float s = on ? m->scale[o + k] : 0; for (int i = 0; i < m->in; i++) p[i * LANES + k] = on ? w[i] * s : 0; }
}
KERNEL void rows(const float *x, int xs, const float *p, int in, float *acc, int r) {
  V a[4], b[4]; for (int i = 0; i < r; i++) a[i] = b[i] = (V){0};
  for (int k = 0; k < in; k++, p += LANES) { const V w = *(const V *)p, z = *(const V *)(p + W8); for (int i = 0; i < r; i++) { const float f = x[(size_t)i * xs + k]; a[i] += w * f; b[i] += z * f; } }
  for (int i = 0; i < r; i++) { *(V *)(acc + i * LANES) = a[i]; *(V *)(acc + i * LANES + W8) = b[i]; }
}
KERNEL void mul(const Mat *m, const float *x, int n, float *y, float *p) {
  float acc[4 * LANES];
  for (int o = 0; o < m->out; o += LANES) { unpack(m, o, p); const int e = m->out - o < LANES ? m->out - o : LANES;
    for (int i = 0; i < n; i += 4) { const int r = n - i < 4 ? n - i : 4; if (r == 4) rows(x + (size_t)i * m->in, m->in, p, m->in, acc, 4); else for (int q = 0; q < r; q++) rows(x + (size_t)(i + q) * m->in, m->in, p, m->in, acc + q * LANES, 1);
      for (int q = 0; q < r; q++) for (int k = 0; k < e; k++) y[(size_t)(i + q) * m->out + o + k] = acc[q * LANES + k] + m->bias[o + k]; } }
}
KERNEL float gelu(const float *t, float x) { if (x <= -8) return 0; if (x >= 8) return x; const float f = (x + 8) * 256; const int i = (int)f; return i >= 4096 ? x : t[i] + (t[i + 1] - t[i]) * (f - i); }
KERNEL void norm(const float *x, const float *w, const float *b, float *y) {
  for (int i = 0; i < N; i++, x += D, y += D) { double s = 0, q = 0; for (int k = 0; k < D; k++) s += x[k]; const float m = (float)(s / D); for (int k = 0; k < D; k++) { const float d = x[k] - m; q += d * d; }
    const float f = 1 / sqrtf((float)(q / D) + 1e-6f); for (int k = 0; k < D; k++) y[k] = (x[k] - m) * f * w[k] + b[k]; }
}
/// each head: softmax(q k' / sqrt(d)) v
KERNEL void attend(const float *z, float *y) {
  const float s = 1 / sqrtf((float)HD); float e[N];
  for (int i = 0; i < N; i++) for (int h = 0; h < H; h++) { const float *q = z + (size_t)i * 3 * D + h * HD; float *o = y + (size_t)i * D + h * HD, mx = -1e30f;
    for (int j = 0; j < N; j++) { const float *k = z + (size_t)j * 3 * D + D + h * HD; V a = {0}; for (int c = 0; c < HD; c += W8) a += *(const V *)(q + c) * *(const V *)(k + c); float t = 0; for (int c = 0; c < W8; c++) t += a[c]; e[j] = t * s; if (e[j] > mx) mx = e[j]; }
    float t = 0; for (int j = 0; j < N; j++) { e[j] = expf(e[j] - mx); t += e[j]; } t = 1 / t; V a[HD / W8]; for (int c = 0; c < HD / W8; c++) a[c] = (V){0};
    for (int j = 0; j < N; j++) { const float w = e[j] * t; if (w < 1e-9f) continue; const float *v = z + (size_t)j * 3 * D + 2 * D + h * HD; for (int c = 0; c < HD / W8; c++) a[c] += *(const V *)(v + c * W8) * w; }
    for (int c = 0; c < HD / W8; c++) *(V *)(o + c * W8) = a[c]; }
}
/// px: S*S*3 floats, 0...1. p: likelihood of being turned right 0, 1, 2, 3 times
KERNEL int forward(const NOrient *o, const float *px, float p[4]) {
  static const float mean[3] = {.485f, .456f, .406f}, sd[3] = {.229f, .224f, .225f};
  float *a = malloc(sizeof(float) * ((size_t)N * (D + D + M + D) + (size_t)LANES * M + (size_t)(N - 1) * PX)); if (!a) return 0;
  float *x = a, *t = x + N * D, *z = t + N * D, *y = z + N * M, *w = y + N * D, *q = w + LANES * M;
  for (int i = 0; i < N - 1; i++) for (int c = 0; c < 3; c++) for (int r = 0; r < P; r++) for (int k = 0; k < P; k++) q[(size_t)i * PX + (c * P + r) * P + k] = (px[(((size_t)(i / G) * P + r) * S + (i % G) * P + k) * 3 + c] - mean[c]) / sd[c];
  mul(&o->patch, q, N - 1, x + D, w); memcpy(x, o->cls, D * sizeof(float)); for (int i = 0; i < N * D; i++) x[i] += o->pos[i];
  for (int l = 0; l < L; l++) { const Block *b = &o->b[l];
    norm(x, b->n1, b->b1, t); mul(&b->qkv, t, N, z, w); attend(z, y); mul(&b->proj, y, N, t, w); for (int i = 0; i < N; i++) for (int k = 0; k < D; k++) x[i * D + k] += t[i * D + k] * b->g1[k];
    norm(x, b->n2, b->b2, t); mul(&b->f1, t, N, z, w); for (int i = 0; i < N * M; i++) z[i] = gelu(o->gelu, z[i]); mul(&b->f2, z, N, t, w); for (int i = 0; i < N; i++) for (int k = 0; k < D; k++) x[i * D + k] += t[i * D + k] * b->g2[k]; }
  norm(x, o->nw, o->nb, t); float y4[4]; mul(&o->head, t, 1, y4, w); float m = y4[0], s = 0; for (int i = 1; i < 4; i++) if (y4[i] > m) m = y4[i]; for (int i = 0; i < 4; i++) s += p[i] = expf(y4[i] - m); for (int i = 0; i < 4; i++) p[i] /= s;
  free(a); return 1;
}
static int seePlain(const NOrient *o, const float *px, float p[4]) { return forward(o, px, p); }
#if defined(__x86_64__)
__attribute__((target("avx2,fma"))) static int seeFast(const NOrient *o, const float *px, float p[4]) { return forward(o, px, p); }
#else
#define seeFast seePlain
#endif
NOrient *no_open(const void *data, size_t size) {
  const uint8_t *d = data, *end = d + size; if (!data || size < 16 || memcmp(d, "NORIENT1", 8) || ((uintptr_t)data & 3)) return NULL;
  NOrient *o = calloc(1, sizeof *o); if (!o) return NULL; d += 16; int ok = 1;
#define FLOATS(p, n) do { p = (const float *)d; if ((size_t)(end - d) < (size_t)(n) * 4) { ok = 0; goto done; } d += (size_t)(n) * 4; } while (0)
#define MATRIX(m, I, O) do { m.in = I; m.out = O; FLOATS(m.scale, O); FLOATS(m.bias, O); m.w = (const int8_t *)d; const size_t z = ((size_t)(I) * (O) + 3) & ~(size_t)3; if ((size_t)(end - d) < z) { ok = 0; goto done; } d += z; } while (0)
  FLOATS(o->cls, D); FLOATS(o->pos, N * D); MATRIX(o->patch, PX, D);
  for (int l = 0; l < L; l++) { Block *b = &o->b[l]; FLOATS(b->n1, D); FLOATS(b->b1, D); FLOATS(b->g1, D); FLOATS(b->n2, D); FLOATS(b->b2, D); FLOATS(b->g2, D); MATRIX(b->qkv, D, 3 * D); MATRIX(b->proj, D, D); MATRIX(b->f1, D, M); MATRIX(b->f2, M, D); }
  FLOATS(o->nw, D); FLOATS(o->nb, D); MATRIX(o->head, D, 4); ok = d == end;
done:
  if (!ok) { free(o); return NULL; }
  for (int i = 0; i <= 4096; i++) { const double x = i / 256.0 - 8; o->gelu[i] = (float)(x * .5 * (1 + erf(x * M_SQRT1_2))); }
#if defined(__x86_64__)
  __builtin_cpu_init(); o->fast = __builtin_cpu_supports("avx2") && __builtin_cpu_supports("fma");
#endif
  return o;
}
void no_close(NOrient *o) { free(o); }

// ---- the picture, shrunk to 224 x 224 with grey bars ----
static float cubic(float x) { x = fabsf(x); return x < 1 ? (1.5f * x - 2.5f) * x * x + 1 : x < 2 ? ((-.5f * x + 2.5f) * x - 4) * x + 2 : 0; }
/// weights of one axis: each output from[i] and count[i], k a row
static int taps(int in, int out, int **from, int **count, float **w) {
  const float s = (float)in / out, f = s > 1 ? s : 1, u = 2 * f; const int k = (int)ceilf(u) * 2 + 1; *from = malloc(out * sizeof(int)); *count = malloc(out * sizeof(int)); *w = malloc((size_t)out * k * sizeof(float)); if (!*from || !*count || !*w) return 0;
  for (int i = 0; i < out; i++) { const float c = (i + .5f) * s; int a = (int)(c - u + .5f), b = (int)(c + u + .5f); if (a < 0) a = 0; if (b > in) b = in; float t = 0; for (int j = a; j < b; j++) t += (*w)[(size_t)i * k + j - a] = cubic((j + .5f - c) / f); for (int j = a; j < b; j++) (*w)[(size_t)i * k + j - a] /= t; (*from)[i] = a; (*count)[i] = b - a; }
  return k;
}
static float *letterbox(const uint8_t *rgb, int w, int h, int stride) {
  const float s = (float)S / (w > h ? w : h); int ow = (int)lrintf(w * s), oh = (int)lrintf(h * s); ow = ow < 1 ? 1 : ow > S ? S : ow; oh = oh < 1 ? 1 : oh > S ? S : oh;
  int *fx = 0, *cx = 0, *fy = 0, *cy = 0; float *wx = 0, *wy = 0, *t = malloc((size_t)h * ow * 3 * sizeof(float)), *o = malloc(S * S * 3 * sizeof(float)); const int kx = taps(w, ow, &fx, &cx, &wx), ky = taps(h, oh, &fy, &cy, &wy);
  if (t && o && kx && ky) {
    for (int y = 0; y < h; y++) for (int x = 0; x < ow; x++) { float a[3] = {0}; for (int j = 0; j < cx[x]; j++) { const uint8_t *q = rgb + ((size_t)y * w + fx[x] + j) * stride; const float c = wx[(size_t)x * kx + j]; for (int k = 0; k < 3; k++) a[k] += q[k] * c; } for (int k = 0; k < 3; k++) t[((size_t)y * ow + x) * 3 + k] = a[k] < 0 ? 0 : a[k] > 255 ? 255 : a[k]; }
    for (int i = 0; i < S * S * 3; i++) o[i] = 128 / 255.f;
    const int x0 = (S - ow) / 2, y0 = (S - oh) / 2; for (int y = 0; y < oh; y++) for (int x = 0; x < ow; x++) { float a[3] = {0}; for (int j = 0; j < cy[y]; j++) { const float c = wy[(size_t)y * ky + j], *q = t + ((size_t)(fy[y] + j) * ow + x) * 3; for (int k = 0; k < 3; k++) a[k] += q[k] * c; } for (int k = 0; k < 3; k++) o[((size_t)(y + y0) * S + x + x0) * 3 + k] = (a[k] < 0 ? 0 : a[k] > 255 ? 255 : a[k]) / 255; }
  } else { free(o); o = NULL; }
  free(t); free(fx); free(cx); free(fy); free(cy); free(wx); free(wy); return o;
}
typedef struct { const NOrient *o; const float *px; int turn, ok; float p[4]; } Look;
static void *look(void *v) {
  Look *l = v; float *t = malloc(S * S * 3 * sizeof(float)); if (!t) return NULL;
  for (int y = 0; y < S; y++) for (int x = 0; x < S; x++) { const int e = S - 1, sx = l->turn == 0 ? x : l->turn == 1 ? y : l->turn == 2 ? e - x : e - y, sy = l->turn == 0 ? y : l->turn == 1 ? e - x : l->turn == 2 ? e - y : x; memcpy(t + (y * S + x) * 3, l->px + (sy * S + sx) * 3, 3 * sizeof(float)); }
  l->ok = (l->o->fast ? seeFast : seePlain)(l->o, t, l->p); free(t); return NULL;
}
int no_look(const NOrient *o, const uint8_t *rgb, int w, int h, int stride, float logp[4]) {
  if (!o || !rgb || w < 2 || h < 2 || w > 16384 || h > 16384 || (stride != 3 && stride != 4)) return 0;
  float *px = letterbox(rgb, w, h, stride); if (!px) return 0;
  Look l[4]; pthread_t th[4]; int on[4]; pthread_attr_t at; pthread_attr_init(&at); pthread_attr_setstacksize(&at, 1 << 20);
  for (int i = 0; i < 4; i++) { l[i] = (Look){.o = o, .px = px, .turn = i}; on[i] = i && !pthread_create(&th[i], &at, look, &l[i]); }
  look(&l[0]); for (int i = 1; i < 4; i++) if (on[i]) pthread_join(th[i], NULL); else look(&l[i]);
  pthread_attr_destroy(&at); free(px); int ok = 1; for (int i = 0; i < 4; i++) logp[i] = 0;
  // turned right i times and seen as turned right c times: it needs i - c more or, from where it was, r with r + c = i
  for (int i = 0; i < 4; i++) { ok &= l[i].ok; for (int r = 0; r < 4; r++) { const float p = l[i].p[(i - r) & 3]; logp[r] += logf(p > 1e-6f ? p : 1e-6f) / 4; } }
  return ok;
}

// ---- the roll ----
// What a strip of film adds: it went into the holder one way up, so its landscape frames all have the same rotation, and most people turn the camera
// to the same side for portraits. Both can change along a roll (the next strip, another hand), so they are followed frame by frame, forwards and backwards.
int no_roll(int n, const float *logp, const uint8_t *hand, uint8_t *rot, float *sure) {
  enum { K = 4 }; static const float level = .62f, usual = .30f, other = .05f, wrong = .03f, flip = .03f, swap = .10f;
  if (n < 1) return 1;
  float prior[K][4], step[K][K]; double *e = malloc(sizeof(double) * (size_t)n * K * 2), *b = e ? e + (size_t)n * K : NULL; if (!e) return 0;
  for (int k = 0; k < K; k++) { const int f = k & 1, h = k >> 1, p = 1 + 2 * (f ^ h); prior[k][2 * f] = level; prior[k][2 - 2 * f] = wrong; prior[k][p] = usual; prior[k][4 - p] = other; for (int j = 0; j < K; j++) step[k][j] = ((k ^ j) & 1 ? flip : 1 - flip) * ((k ^ j) & 2 ? swap : 1 - swap); }
#define SEEN(i, r) (hand && hand[i] < 4 ? (hand[i] == (r)) : exp(logp[(i) * 4 + (r)] - top[i & 1]))
  float top[2]; double w[K];
#define TOP(i) do { float t = logp[(i) * 4]; for (int r = 1; r < 4; r++) if (logp[(i) * 4 + r] > t) t = logp[(i) * 4 + r]; top[(i) & 1] = t; } while (0)
  for (int i = 0; i < n; i++) { TOP(i); double s = 0; for (int k = 0; k < K; k++) { double a = i ? 0 : 1; if (i) for (int j = 0; j < K; j++) a += e[(i - 1) * K + j] * step[j][k]; b[i * K + k] = a; /* before this photo is looked at */ double m = 0; for (int r = 0; r < 4; r++) m += prior[k][r] * SEEN(i, r); s += e[i * K + k] = a * m; } for (int k = 0; k < K; k++) e[i * K + k] /= s; }
  for (int k = 0; k < K; k++) w[k] = 1;
  for (int i = n - 1; i >= 0; i--) { TOP(i); double p[4] = {0}, s = 0, v[K], z = 0; for (int r = 0; r < 4; r++) { for (int k = 0; k < K; k++) p[r] += b[i * K + k] * w[k] * prior[k][r]; s += p[r] *= SEEN(i, r); }
    int m = 0; for (int r = 1; r < 4; r++) if (p[r] > p[m]) m = r; rot[i] = (uint8_t)m; if (sure) sure[i] = (float)(p[m] / s);
    for (int j = 0; j < K; j++) { v[j] = 0; for (int k = 0; k < K; k++) { double q = 0; for (int r = 0; r < 4; r++) q += prior[k][r] * SEEN(i, r); v[j] += step[j][k] * q * w[k]; } z += v[j]; } for (int j = 0; j < K; j++) w[j] = v[j] / z; }
  free(e); return 1;
}

// ---- the negative as a positive, for the grids ----
static double light(double x) { x /= 255; x = x <= .04045 ? x / 12.92 : pow((x + .055) / 1.055, 2.4); return x < 1e-5 ? 1e-5 : x; }
static double display(double v) { v = v < 0 ? 0 : v > 1 ? 1 : v; return v <= .0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - .055; }
static double clamp(double x, double a, double b) { return x < a ? a : x > b ? b : x; }
/// how much of a row or column is not picture: the opaque holder and its shadow, bare light, or clear film
static float edge(const uint8_t *q, size_t step, int n, const int base[6]) {
  int c = 0; for (int i = 0; i < n; i++, q += step) c += (q[0] < 34 && q[1] < 34 && q[2] < 34) || (q[0] > 246 && q[1] > 246 && q[2] > 246) || (q[0] >= base[0] && q[1] >= base[1] && q[2] >= base[2]) || (q[0] <= base[3]) + (q[1] <= base[4]) + (q[2] <= base[5]) > 1; return (float)c / n;
}
static int trim(const uint8_t *q, ptrdiff_t next, size_t step, int n, int most, const int base[6]) { int last = 0; for (int i = 0; i < most; i++) if (edge(q + next * i, step, n, base) > .5f) last = i + 1; else if (i - last > most / 6) break; return last ? last + 1 + most / 32 : 0; /* and its soft edge */ }
void no_positive(const uint8_t *rgb, int w, int h, int stride, uint8_t *out, float box[4]) {
  int hist[3][256] = {{0}}, n = 0; double rg = 0, gb = 0, rg2 = 0, gb2 = 0; const int x0 = (int)floor(w * .16), x1 = (int)ceil(w * .84), y0 = (int)floor(h * .16), y1 = (int)ceil(h * .84);
  for (int all = 0; all < 2; all++) { memset(hist, 0, sizeof hist); n = 0; rg = gb = rg2 = gb2 = 0;
    for (int y = y0; y < y1; y++) for (int x = x0; x < x1; x++) { const uint8_t *q = rgb + ((size_t)y * w + x) * stride; const int r = q[0], g = q[1], b = q[2];
      if (!all && ((r <= 18 && g <= 18 && b <= 18) || (r >= 252 && g >= 252 && b >= 252))) continue; // the holder or bare light
      hist[0][r]++; hist[1][g]++; hist[2][b]++; n++; const double lr = log(r > 1 ? r : 1), lg = log(g > 1 ? g : 1), lb = log(b > 1 ? b : 1); rg += lr - lg; gb += lg - lb; rg2 += (lr - lg) * (lr - lg); gb2 += (lg - lb) * (lg - lb); }
    if (n >= (x1 - x0) * (double)(y1 - y0) * .12 && n >= 16) break; }
  double k[3], wh[3], md[3], g[3], m[3]; int base[6]; const double z = n > 1 ? n : 1;
  for (int c = 0; c < 3; c++) { double *to[3] = {&k[c], &wh[c], &md[c]}; const double at[3] = {.992, .008, .5}; for (int i = 0; i < 3; i++) { long s = 0; int v = 0; for (; v < 255; v++) if ((s += hist[c][v]) >= at[i] * n) break; *to[i] = -log10(light(v)); if (!i) base[c] = (int)(v * .97); if (i == 1) base[3 + c] = (int)(v * .96); } }
  const double a = rg2 / z - rg / z * (rg / z), b = gb2 / z - gb / z * (gb / z); const int grey = sqrt((a > 0 ? a : 0) + (b > 0 ? b : 0)) < .05 && (fabs(rg) + fabs(gb)) / z < .12;
  for (int c = 0; c < 3; c++) m[c] = clamp((md[c] - k[c]) / fmax(.08, wh[c] - k[c]), .14, .86);
  const double aim = (m[0] + m[1] + m[2]) / 3 * .55 + .48 * .45, paper = 1.28, top = pow(10, paper) - 1; uint8_t t[3][256];
  for (int c = 0; c < 3; c++) { g[c] = clamp(log(clamp(m[c] + .82 * (aim - m[c]), .12, .88)) / log(m[c]), .55, 1.75);
    for (int i = 0; i < 256; i++) { double u = (-log10(light(i)) - k[c]) / fmax(.08, wh[c] - k[c]); if (u > 1) u = 1; if (u < 0) u = 0; double y = display((pow(10, paper * pow(u, g[c])) - 1) / top); y = clamp(y - .1 * sin(2 * M_PI * y) / (2 * M_PI), 0, 1); t[c][i] = (uint8_t)lrint(y * 255); } }
  if (box) { box[0] = box[1] = 0; box[2] = box[3] = 1; if (w >= 32 && h >= 32) { const size_t row = (size_t)w * stride; const int mx = w * 14 / 100, my = h * 14 / 100; // the middle of each side decides, corners belong to two sides
      const uint8_t *cy = rgb + row * (h / 6), *cx = rgb + (size_t)(w / 6) * stride; const int ny = h - h / 6 * 2, nx = w - w / 6 * 2;
      box[0] = (float)trim(cy, stride, row, ny, mx, base) / w; box[2] = 1 - (float)trim(cy + row - stride, -(ptrdiff_t)stride, row, ny, mx, base) / w; box[1] = (float)trim(cx, (ptrdiff_t)row, stride, nx, my, base) / h; box[3] = 1 - (float)trim(cx + row * (h - 1), -(ptrdiff_t)row, stride, nx, my, base) / h; } }
  for (size_t i = 0, e = (size_t)w * h; i < e; i++) { const uint8_t *q = rgb + i * stride; uint8_t *o = out + i * stride; const float r = t[0][q[0]], gr = t[1][q[1]], bl = t[2][q[2]], y = .299f * r + .587f * gr + .114f * bl, s = grey ? 0 : 1.1f; // black and white film has no colour of its own
    const float v[3] = {r, gr, bl};
    for (int c = 0; c < 3; c++) o[c] = (uint8_t)lrintf((float)clamp(y + s * (v[c] - y), 0, 255));
    if (stride == 4) o[3] = 255; }
}

// ---- did you change this photo? ----
static const char *skip(const char *p, const char *e) { // over one Lua value: text, a table, a number, true, false
  if (p < e && *p == '"') { for (p++; p < e && *p != '"'; p++) if (*p == '\\') p++; return p < e ? p + 1 : e; }
  if (p < e && *p == '{') { int d = 0; while (p < e) { if (*p == '"') { p = skip(p, e); continue; } if (*p == '{') d++; else if (*p == '}' && !--d) return p + 1; p++; } return e; }
  while (p < e && *p != ',' && *p != '}') p++;
  return p;
}
static const char *entry(const char *p, const char *e, const char **key, size_t *n) { // the next name in a table; the value starts at the returned place
  while (p < e && (*p == ',' || *p == ' ' || *p == '\n')) p++;
  if (p >= e || *p == '}') return NULL;
  *key = p; *n = 0; if (*p != '[') return p;
  const char *q = *++p == '"' ? skip(p, e) : p; if (*p == '"') { if (q - p < 2) return NULL; *key = p + 1; *n = (size_t)(q - p) - 2; } else { while (q < e && *q != ']') q++; *key = p; *n = (size_t)(q - p); }
  while (q < e && *q != '=') q++;
  return q < e ? q + 1 : NULL;
}
static int straight(const char *p, const char *e) { double v[4] = {0, 0, 0, 0}; int n = 0; const char *k; size_t l; for (p++; (p = entry(p, e, &k, &l)); p = skip(p, e)) { const int i = l ? atoi(k) - 1 : n; if (i < 0 || i > 3) return 0; v[i] = strtod(p, NULL); n++; } return !n || (n == 4 && !v[0] && !v[1] && v[2] == 255 && v[3] == 255); }
int no_touched(const char *s, double temperature, double tint) {
  static const char *const slider[] = {"Exposure2012", "Contrast2012", "Highlights2012", "Shadows2012", "Whites2012", "Blacks2012", "Clarity2012", "Texture", "Dehaze", "Vibrance", "Saturation", "LuminanceSmoothing", "ShadowTint", "RedHue", "GreenHue", "BlueHue", "RedSaturation", "GreenSaturation", "BlueSaturation", "HueAdjustment", "SaturationAdjustment", "LuminanceAdjustment", "SplitToningShadowSaturation", "SplitToningHighlightSaturation", "ColorGradeMidtoneSat", "ColorGradeGlobalSat", "ColorGradeShadowLum", "ColorGradeMidtoneLum", "ColorGradeHighlightLum", "ColorGradeGlobalLum", "PostCropVignetteAmount", "GrainAmount", "GrayMixer", NULL};
  if (!s) return 0;
  const char *e = s + strlen(s), *p = strstr(s, "[\"settings\"]={"), *k; size_t n; int r = 0; p = p ? p + 13 : strchr(s, '{'); if (!p) return 0;
#define IS(t) (n == sizeof t - 1 && !memcmp(k, t, n))
#define STARTS(t) (n >= strlen(t) && !memcmp(k, t, strlen(t)))
  for (p++; (p = entry(p, e, &k, &n)); p = skip(p, e)) { const double v = strtod(p, NULL);
    if (STARTS("ToneCurvePV2012")) { if (*p == '{' && !straight(p, e)) r |= 1; }
    else if (STARTS("ToneCurveName") || IS("CropConstrainToWarp") || IS("CropUnit")) continue;
    else if (IS("CropLeft") || IS("CropTop")) { if (v > 1e-6) r |= 2; }
    else if (IS("CropRight") || IS("CropBottom")) { if (v < 1 - 1e-6) r |= 2; }
    else if (IS("CropAngle")) { if (fabs(v) > 1e-6) r |= 2; }
    else if (IS("Temperature")) { if (temperature > 0 && fabs(v - temperature) > 1) r |= 4; }
    else if (IS("Tint")) { if (temperature > 0 && fabs(v - tint) > 1) r |= 4; }
    else if (IS("Sharpness")) { if (v != 40) r |= 1; }
    else if (IS("ColorNoiseReduction")) { if (v != 25) r |= 1; }
    else if (IS("ConvertToGrayscale")) { if (*p == 't') r |= 1; }
    else if (IS("NegativesFilm")) { if (*p == '"' && p[1] != '"') r |= 1; }
    else if (IS("Look")) { if (*p == '{' && p[1] != '}') r |= 1; }
    else if (v != 0) for (int i = 0; slider[i]; i++) if (STARTS(slider[i])) { r |= 1; break; } }
  return r;
}

int no_films(int n, const int *film, const uint8_t *mark, int *out) {
  int k = 0, last = n > 0 ? film[0] : -1;
  for (int i = 0; i < n; i++) { int cut = 0;
    if (film[i] >= 0) { cut = i > 0 && last >= 0 && film[i] != last; last = film[i]; }
    for (int j = i - 3; cut && j <= i + 3; j++) if (j >= 0 && j < n && j != i && mark && mark[j] == 1) cut = 0;
    if (mark && mark[i]) cut = mark[i] == 1;
    if (cut && i) k++;
    out[i] = k; }
  return n > 0 ? k + 1 : 0;
}
