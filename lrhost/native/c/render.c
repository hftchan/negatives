// The picture maths of web/camraw.js in C: camera colour -> profile -> curves -> film look -> chosen colour space.
// Uses Apple GCD workqueues on iOS/macOS (zero thread-creation overhead, automatic P-core/E-core load balancing) and hardware FP16 on ARM64.
#include "native.h"
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <unistd.h>
#endif
#ifdef __APPLE__
#include <dispatch/dispatch.h>
#endif

int nr_cores = 0;
typedef struct { void (*f)(void *, int, int); void *ctx; int n; atomic_int next, id; } Job;
static void *run(void *x) { Job *j = x; int w = atomic_fetch_add(&j->id, 1), i; while ((i = atomic_fetch_add(&j->next, 1)) < j->n) j->f(j->ctx, i, w); return 0; }
#ifdef __APPLE__
static void gcd_run(void *x, size_t idx) { (void)idx; run(x); }
#endif
void nr_parallel_n(int n, int max_workers, void (*f)(void *ctx, int i, int worker), void *ctx) {
  if (n <= 0) return;
  if (!nr_cores) {
#ifdef _WIN32
    SYSTEM_INFO si; GetSystemInfo(&si); nr_cores = (int)si.dwNumberOfProcessors;
#else
    nr_cores = (int)sysconf(_SC_NPROCESSORS_ONLN);
#endif
  }
  int lim = max_workers > 0 ? max_workers : nr_cores;
  int k = n < lim ? n : lim;
  if (k > 16) k = 16;
  if (k <= 1) { for (int i = 0; i < n; i++) f(ctx, i, 0); return; }
  Job j = {f, ctx, n, 0, 0};
#ifdef __APPLE__
  dispatch_apply_f((size_t)k, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), &j, gcd_run);
#else
  pthread_t t[16]; int made = 0; pthread_attr_t a; pthread_attr_init(&a); pthread_attr_setstacksize(&a, 1 << 20);
  for (int i = 1; i < k; i++) if (!pthread_create(&t[made], &a, run, &j)) made++;
  run(&j);
  for (int i = 0; i < made; i++) pthread_join(t[i], 0);
  pthread_attr_destroy(&a);
#endif
}
void nr_parallel(int n, void (*f)(void *ctx, int i, int worker), void *ctx) { nr_parallel_n(n, nr_cores, f, ctx); }

#include <time.h>
double nr_bench_memcpy(size_t bytes, int iters) {
  uint8_t *a = malloc(bytes), *b = malloc(bytes);
  if (!a || !b) { free(a); free(b); return 0.0; }
  memset(a, 0x5A, bytes); memset(b, 0, bytes);
  struct timespec t0, t1;
  clock_gettime(CLOCK_MONOTONIC, &t0);
  for (int i = 0; i < iters; i++) {
    a[i & 4095] = (uint8_t)i;
    memcpy(b, a, bytes);
    __asm__ volatile("" : : "r"(a), "r"(b) : "memory");
  }
  clock_gettime(CLOCK_MONOTONIC, &t1);
  double sec = (t1.tv_sec - t0.tv_sec) + (t1.tv_nsec - t0.tv_nsec) * 1e-9;
  free(a); free(b);
  return sec > 1e-6 ? ((double)bytes * 2.0 * iters) / sec / 1e9 : 0.0;
}

#define TN 4096
static float HALF[65536], ENC[NR_T], DEC[NR_T], G22[NR_T], G18[NR_T], D22[NR_T], D18[NR_T]; static pthread_once_t once = PTHREAD_ONCE_INIT;
static double enc(double x) { return x <= .0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - .055; }
static double dec(double x) { return x <= .04045 ? x / 12.92 : pow((x + .055) / 1.055, 2.4); }
static double enc_romm(double x) { return x < (1.0 / 512.0) ? 16.0 * x : pow(x, 1.0 / 1.8); }
static double dec_romm(double x) { return x < (16.0 / 512.0) ? x / 16.0 : pow(x, 1.8); }
static void init(void) {
  for (int i = 0; i < 65536; i++) { int e = i >> 10 & 31, m = i & 1023; double v = e == 0 ? m * 0x1p-24 : e == 31 ? 0 : (1 + m / 1024.) * pow(2, e - 15); HALF[i] = i & 32768 ? -v : v; }
  for (int i = 0; i < NR_T; i++) { double x = i / (double)TN; if (x > 1) x = 1; ENC[i] = (float)enc(x); DEC[i] = (float)dec(x); G22[i] = (float)pow(x, 1 / 2.2); G18[i] = (float)enc_romm(x); D22[i] = (float)pow(x, 2.2); D18[i] = (float)dec_romm(x); }
}
static inline float h2f(uint16_t h) {
#if defined(__aarch64__) || defined(__ARM_FP16_FORMAT_IEEE)
  union { uint16_t u; __fp16 f; } v = {h}; return (float)v.f;
#else
  return HALF[h];
#endif
}
static inline uint16_t f2h(float f) {
#if defined(__aarch64__) || defined(__ARM_FP16_FORMAT_IEEE)
  union { __fp16 f; uint16_t u; } v; v.f = (__fp16)(f < 6e-5f ? 6e-5f : f); return v.u;
#else
  union { float f; uint32_t u; } q; q.f = f < 6.2e-5f ? 6.2e-5f : f; return (uint16_t)((q.u >> 13) - 0x1C000);
#endif
}
static inline float at(const float *t, float x) { x = x <= 0 ? 0 : x >= 1 ? TN : x * TN; int i = (int)x; return t[i] + (t[i + 1] - t[i]) * (x - i); }
static inline float cl(float x) { return x < 0 ? 0 : x > 1 ? 1 : x; }
/* the table is too coarse near black for sRGB encode, where the curve is steep */
static inline float encf(float x) { return x < .02f ? (x <= .0031308f ? (x < 0 ? 0 : 12.92f * x) : 1.055f * powf(x, 1 / 2.4f) - .055f) : at(ENC, x); }
/* sRGB decode is smooth everywhere above 0.04045; linear below */
static inline float decf(float x) { return x <= .04045f ? (x < 0 ? 0 : x * (1.f / 12.92f)) : at(DEC, x); }

void nr_half(const uint16_t *in, float *out, size_t n) { pthread_once(&once, init); for (size_t i = 0; i < n; i++) out[i] = h2f(in[i]); }

/* O(N) natural cubic spline through x,y pairs in 0..255 -> NR_T table */
void nr_spline(const double *pts, int count, float *out) {
  int n = count / 2;
  if (n <= 0) { for (int i = 0; i < NR_T; i++) { float v = (float)i / (float)TN; out[i] = v > 1.f ? 1.f : v; } return; }
  double x[256], y[256], m[256] = {0}, u[256] = {0}, q[256] = {0};
  if (n > 256) n = 256;
  for (int i = 0; i < n; i++) { x[i] = pts[2 * i] / 255.0; y[i] = pts[2 * i + 1] / 255.0; }
  if (n > 2) {
    for (int i = 1; i < n - 1; i++) {
      double dx0 = x[i] - x[i - 1], dx1 = x[i + 1] - x[i], dx2 = x[i + 1] - x[i - 1];
      double s = dx2 > 1e-12 ? dx0 / dx2 : 0.0, p = s * q[i - 1] + 2.0;
      q[i] = (s - 1.0) / p;
      double d1 = dx1 > 1e-12 ? (y[i + 1] - y[i]) / dx1 : 0.0;
      double d0 = dx0 > 1e-12 ? (y[i] - y[i - 1]) / dx0 : 0.0;
      u[i] = (6.0 * (d1 - d0) / (dx2 > 1e-12 ? dx2 : 1.0) - s * u[i - 1]) / p;
    }
    for (int i = n - 2; i > 0; i--) m[i] = q[i] * m[i + 1] + u[i];
  }
  int seg = 0;
  for (int k = 0; k < NR_T; k++) {
    double v = k < TN ? (double)k / (double)TN : 1.0;
    double res;
    if (v <= x[0]) res = y[0];
    else if (v >= x[n - 1]) res = y[n - 1];
    else {
      while (seg < n - 2 && v > x[seg + 1]) seg++;
      double h = x[seg + 1] - x[seg];
      if (h < 1e-12) { res = y[seg]; }
      else {
        double a = (x[seg + 1] - v) / h, b = (v - x[seg]) / h;
        res = a * y[seg] + b * y[seg + 1] + ((a * a * a - a) * m[seg] + (b * b * b - b) * m[seg + 1]) * h * h / 6.0;
      }
    }
    out[k] = (float)(res < 0.0 ? 0.0 : res > 1.0 ? 1.0 : res);
  }
}

/* Fast half-float RGBA -> smaller half-float RGBA (e.g. SMALL -> THUMB in <0.3ms) */
typedef struct { const uint16_t *in; int w, h, W, H; uint16_t *out; } PShr;
static void pshr_row(void *ctx, int y, int wk) {
  (void)wk; PShr *s = ctx;
  int j0 = (int)((int64_t)y * s->h / s->H), j1 = (int)((int64_t)(y + 1) * s->h / s->H); if (j1 <= j0) j1 = j0 + 1;
  uint16_t *o = s->out + 4 * (size_t)y * s->W;
  for (int x = 0; x < s->W; x++, o += 4) {
    int k0 = (int)((int64_t)x * s->w / s->W), k1 = (int)((int64_t)(x + 1) * s->w / s->W); if (k1 <= k0) k1 = k0 + 1;
    float r = 0, g = 0, b = 0;
    for (int j = j0; j < j1; j++) {
      const uint16_t *q = s->in + 4 * ((size_t)j * s->w + k0);
      for (int k = k0; k < k1; k++, q += 4) { r += h2f(q[0]); g += h2f(q[1]); b += h2f(q[2]); }
    }
    float inv = 1.f / (float)((j1 - j0) * (k1 - k0));
    o[0] = f2h(r * inv); o[1] = f2h(g * inv); o[2] = f2h(b * inv); o[3] = 0x3C00;
  }
}
uint16_t *nr_pic_shrink(const uint16_t *in, int w, int h, int maxlong, int *ow, int *oh) {
  pthread_once(&once, init);
  int L = w > h ? w : h;
  int W = L <= maxlong ? w : (int)((int64_t)w * maxlong / L); if (W < 1) W = 1;
  int H = L <= maxlong ? h : (int)((int64_t)h * maxlong / L); if (H < 1) H = 1;
  *ow = W; *oh = H;
  uint16_t *o = malloc((size_t)W * H * 8); if (!o) return 0;
  PShr s = {in, w, h, W, H, o};
  if (W * H > 40000) nr_parallel(H, pshr_row, &s); else for (int y = 0; y < H; y++) pshr_row(&s, y, 0);
  return o;
}

typedef struct { const uint16_t *im; int w, x0, y0, cw, ch, W, H; float *o; } Cut;
static void cutrow(void *p, int y, int wk) { (void)wk; Cut *c = p; int j0 = (int)((int64_t)y * c->ch / c->H), j1 = (int)((int64_t)(y + 1) * c->ch / c->H); if (j1 <= j0) j1 = j0 + 1;
  for (int x = 0; x < c->W; x++) { int k0 = (int)((int64_t)x * c->cw / c->W), k1 = (int)((int64_t)(x + 1) * c->cw / c->W); if (k1 <= k0) k1 = k0 + 1; float r = 0, g = 0, b = 0; for (int j = j0; j < j1; j++) { const uint16_t *q = c->im + 4 * ((size_t)(c->y0 + j) * c->w + c->x0 + k0); for (int k = k0; k < k1; k++, q += 4) { r += h2f(q[0]); g += h2f(q[1]); b += h2f(q[2]); } } float n = 1.f / ((j1 - j0) * (k1 - k0)), *o = c->o + 3 * ((size_t)y * c->W + x); o[0] = r * n; o[1] = g * n; o[2] = b * n; } }
void nr_cut(const uint16_t *im, int w, int h, int x0, int y0, int cw, int ch, int W, int H, float *o) { (void)h; pthread_once(&once, init); Cut c = {im, w, x0, y0, cw, ch, W, H, o}; if ((long)cw * ch > 60000) nr_parallel(H, cutrow, &c); else for (int y = 0; y < H; y++) cutrow(&c, y, 0); }

/* a curve that keeps the hue: applied to the largest and smallest channel, the middle one follows */
static inline void tone(const float *t, float *a) { float M = fmaxf(a[0], fmaxf(a[1], a[2])), m = fminf(a[0], fminf(a[1], a[2])), d = M - m, fM = at(t, M), fm = at(t, m), q = d > 1e-9f ? (fM - fm) / d : 0; for (int c = 0; c < 3; c++) a[c] = fm + (a[c] - m) * q; }
static void one(const NRPlan *p, const float *in, float *o) { const float *M = p->M; float e = p->e, R = fminf(in[0], p->n[0]), G = fminf(in[1], p->n[1]), B = fminf(in[2], p->n[2]), r = cl((M[0] * R + M[1] * G + M[2] * B) * e), g = cl((M[3] * R + M[4] * G + M[5] * B) * e), b = cl((M[6] * R + M[7] * G + M[8] * B) * e);
  /* Saturation belongs before any curve (measured by RAWmakase): on a negative it is part of the conversion */
  if (p->sat >= 0 && p->sat != 1) { float y = .28804f * r + .711874f * g + .000086f * b, *v[3] = {&r, &g, &b}; static const float L[3] = {.28804f, .711874f, .000086f}; for (int c = 0; c < 3; c++) { float d = p->sat * (*v[c] - y), m = 1 - L[c]; d = d > m ? m : d < -m ? -m : d; *v[c] = y + d > 0 ? y + d : 0; } }
  if (p->hsv) { const float *t = p->hsv; float X = fmaxf(r, fmaxf(g, b)), d = X - fminf(r, fminf(g, b)), h = d > 0 ? (X == r ? (g - b) / d : X == g ? 2 + (b - r) / d : 4 + (r - g) / d) : 0; if (h < 0) h += 6; float sa = X > 0 ? d / X : 0, v = p->srgb ? encf(X) : X;
    float hp = h * p->H * (1.f / 6.f); int h0 = (int)hp; float hf = hp - h0; h0 %= p->H; int h1 = (h0 + 1) % p->H; float sp = sa * (p->S - 1); int s0 = (int)sp; if (s0 > p->S - 2) s0 = p->S - 2; if (s0 < 0) s0 = 0; float sf = sp - s0, vp = v * (p->V - 1); int v0 = (int)vp; if (v0 > p->V - 2) v0 = p->V - 2; if (v0 < 0) v0 = 0; float vf = vp - v0, dh = 0, ds = 0, dv = 0; int V1 = p->V > 1;
    for (int k = 0; k < 8; k++) { float w = (k & 1 ? vf : 1 - vf) * (k & 2 ? hf : 1 - hf) * (k & 4 ? sf : 1 - sf); if (w == 0 || ((k & 1) && !V1)) continue; const float *q = t + 3 * (((size_t)(v0 + (k & 1)) * p->H + (k & 2 ? h1 : h0)) * p->S + s0 + (k >> 2)); dh += w * q[0]; ds += w * q[1]; dv += w * q[2]; }
    h = fmodf(h + dh * (1.f / 60.f), 6.f); if (h < 0) h += 6.f; float S = cl(sa * ds), V = cl(v * dv); if (p->srgb) V = decf(V); int i = (int)h; float f = h - i, P = V * (1 - S), Q = V * (1 - S * f), T = V * (1 - S * (1 - f)); switch (i % 6) { case 0: r = V; g = T; b = P; break; case 1: r = Q; g = V; b = P; break; case 2: r = P; g = V; b = T; break; case 3: r = P; g = Q; b = V; break; case 4: r = T; g = P; b = V; break; default: r = V; g = P; b = Q; } }
  float a[3] = {r, g, b}; if (p->curve) tone(p->curve, a); for (int c = 0; c < 3; c++) a[c] = encf(a[c]); if (p->main) tone(p->main, a); for (int c = 0; c < 3; c++) a[c] = at(p->rgb[c], a[c]);
  if (p->sat < 0) a[0] = a[1] = a[2] = encf(.28804f * decf(a[0]) + .711874f * decf(a[1]) + .000086f * decf(a[2])); /* black and white */
  if (p->lut) { const float *gt = p->gamma == 0 ? 0 : p->gamma == 2 ? G18 : p->gamma == 3 ? G22 : ENC, *dt = p->gamma == 0 ? 0 : p->gamma == 2 ? D18 : p->gamma == 3 ? D22 : DEC; float l[3], v[3], i[3], f[3], u[3], z[3] = {0, 0, 0}; int q0[3], K = p->N; for (int c = 0; c < 3; c++) l[c] = decf(a[c]);
    for (int c = 0; c < 3; c++) { v[c] = p->to[3 * c] * l[0] + p->to[3 * c + 1] * l[1] + p->to[3 * c + 2] * l[2]; i[c] = (gt ? at(gt, v[c]) : cl(v[c])) * (K - 1); q0[c] = (int)i[c]; if (q0[c] > K - 2) q0[c] = K - 2; f[c] = i[c] - q0[c]; }
    for (int k = 0; k < 8; k++) { int x = k >> 2, y = k >> 1 & 1, w = k & 1; float m = (x ? f[0] : 1 - f[0]) * (y ? f[1] : 1 - f[1]) * (w ? f[2] : 1 - f[2]); const float *q = p->lut + 3 * (((size_t)(q0[0] + x) * K + q0[1] + y) * K + q0[2] + w); for (int c = 0; c < 3; c++) z[c] += m * q[c]; }
    for (int c = 0; c < 3; c++) { float h = i[c] / (K - 1), y = cl(h + p->amount * (z[c] - h)); y = dt ? at(dt, y) : y; u[c] = p->gamut ? y + (v[c] - cl(v[c])) : y; } for (int c = 0; c < 3; c++) a[c] = encf(cl(p->from[3 * c] * u[0] + p->from[3 * c + 1] * u[1] + p->from[3 * c + 2] * u[2])); }
  o[0] = a[0]; o[1] = a[1]; o[2] = a[2]; }
typedef struct { const NRPlan *p; const float *in; float *o; size_t n; } Ren; enum { CH = 8192 };
static void renpart(void *x, int i, int w) { (void)w; Ren *r = x; size_t a = (size_t)i * CH, z = a + CH < r->n ? a + CH : r->n; for (; a < z; a++) one(r->p, r->in + 3 * a, r->o + 3 * a); }
void nr_render(const NRPlan *p, const float *in, float *o, size_t n) { pthread_once(&once, init); Ren r = {p, in, o, n}; int k = (int)((n + CH - 1) / CH); if (k > 3) nr_parallel(k, renpart, &r); else for (int i = 0; i < k; i++) renpart(&r, i, 0); }

static inline void space(const float *a, const float *M, int curve, float *o) { float l[3]; for (int c = 0; c < 3; c++) l[c] = decf(a[c]); for (int c = 0; c < 3; c++) { float v = M ? M[3 * c] * l[0] + M[3 * c + 1] * l[1] + M[3 * c + 2] * l[2] : l[c]; o[c] = curve == 0 ? encf(v > 1 ? 1 : v) : curve == 1 ? at(G22, v) : at(G18, v); } }
static inline void store(const float *v, int bits, int stride, void *out, size_t i) { if (bits == 8) { uint8_t *o = (uint8_t *)out + i * stride; for (int c = 0; c < 3; c++) o[c] = (uint8_t)(cl(v[c]) * 255.f + .5f); if (stride == 4) o[3] = 255; } else { uint16_t *o = (uint16_t *)out + i * stride; for (int c = 0; c < 3; c++) o[c] = (uint16_t)(cl(v[c]) * 65535.f + .5f); if (stride == 4) o[3] = 65535; } }
void nr_space(const float *in, size_t n, const float M[9], int curve, int bits, int stride, void *out) { pthread_once(&once, init); float v[3]; for (size_t i = 0; i < n; i++) { space(in + 3 * i, M, curve, v); store(v, bits, stride, out, i); } }

/* ---- the light and detail tools (NRFinish, tools.c). The same sums are in the screen's shaders: GPU.swift and DevelopRenderer.kt ---- */
static inline float lg(const NRFinish *f, const float *c) { float v = .3f * f->gain[0] * c[0] + .6f * f->gain[1] * c[1] + .1f * f->gain[2] * c[2]; return log2f(v > 1e-4f ? v : 1e-4f); }
static inline void look(const float *t, int w, int h, int n, float u, float v, float *o) {   // between the four nearest places of a map
  float x = u * w - .5f, y = v * h - .5f; x = x < 0 ? 0 : x > w - 1 ? w - 1 : x; y = y < 0 ? 0 : y > h - 1 ? h - 1 : y; int i = (int)x, j = (int)y, a = i + 1 < w, b = j + 1 < h; x -= i; y -= j;
  const float *p = t + ((size_t)j * w + i) * n, *q = p + (b ? (size_t)w * n : 0); for (int c = 0; c < n; c++) o[c] = (p[c] * (1 - x) + p[c + (a ? n : 0)] * x) * (1 - y) + (q[c] * (1 - x) + q[c + (a ? n : 0)] * x) * y; }
/* hf: what sharpness and grain add. L: lg of this pixel, already known */
static inline void shine(const NRFinish *f, float u, float v, float L, float hf, float *c) {
  float d = hf, l[3] = {0, 0, 0};
  if (f->base) { float ab[2]; look(f->base, f->bw, f->bh, 2, u, v, ab); float B = ab[0] * L + ab[1], e = L - B; d += (f->clarity > 0 ? .8f : .65f) * f->clarity * e / (1 + fabsf(e) * .8f) - .5f * f->mask * (B - f->middle); }
  if (f->light) look(f->light, f->w, f->h, 3, u, v, l);
  for (int k = 0; k < 3; k++) c[k] *= exp2f(l[k] + d * f->grey[k]); }
void nr_finish_part(const NRFinish *f, float *o, int w, int h, const float p[4]) { if (!f || (!f->light && !f->base)) return;
  for (int y = 0; y < h; y++) for (int x = 0; x < w; x++, o += 3) shine(f, p[0] + (p[2] - p[0]) * (x + .5f) / w, p[1] + (p[3] - p[1]) * (y + .5f) / h, lg(f, o), 0, o); }
/* Sharpness and grain. The fine part of the picture is what differs from the pixels around it, at two distances. Where it follows a contour it is
   detail (sharpness); elsewhere it is the grain of the film (grain) */
static inline float tap(const float *L, int w, float x, float y) { int i = (int)x, j = (int)y; float a = x - i, b = y - j; const float *p = L + (size_t)j * w + i; return (p[0] * (1 - a) + p[1] * a) * (1 - b) + (p[w] * (1 - a) + p[w + 1] * a) * b; }
static float around(const float *L, int w, int x, int y, float r, float *contour) {
  const float *at = L + (size_t)y * w + x; float c = *at, v[3][3], s = 0;
  if (r >= 2) { int a = (int)(r + .5f), b = (int)(r * .5f + .5f);               // whole pixels are close enough here, and quicker
    for (int j = -1; j <= 1; j++) for (int i = -1; i <= 1; i++) { v[j + 1][i + 1] = at[(ptrdiff_t)j * a * w + i * a]; s += (i ? 1 : 2) * (j ? 1 : 2) * (v[j + 1][i + 1] + at[(ptrdiff_t)j * b * w + i * b]); } }
  else
  for (int j = -1; j <= 1; j++) for (int i = -1; i <= 1; i++) { v[j + 1][i + 1] = tap(L, w, x + i * r, y + j * r); s += (i ? 1 : 2) * (j ? 1 : 2) * (v[j + 1][i + 1] + (i || j ? tap(L, w, x + i * r * .5f, y + j * r * .5f) : c)); }
  float hf = c - s / 32, gx = (v[0][2] + v[1][2] + v[2][2] - v[0][0] - v[1][0] - v[2][0]) / 3, gy = (v[2][0] + v[2][1] + v[2][2] - v[0][0] - v[0][1] - v[0][2]) / 3, g = (sqrtf(gx * gx + gy * gy) - NR_FLAT) / (NR_CONTOUR - NR_FLAT);
  g = g < 0 ? 0 : g > 1 ? 1 : g; *contour = g * g * (3 - 2 * g); return hf / (1 + fabsf(hf) * 1.6f); }
/* r: how far sharpness looks, k: how far grain looks, both in pixels of this picture */
static float fine(const NRFinish *f, const float *L, int w, int x, int y, float r, float k) {
  float g, d = 0; if (f->sharp != 0) { float h = around(L, w, x, y, r, &g); d += 2.2f * f->sharp * g * h; }
  if (f->grain != 0 || f->even != 0) {
    float h = around(L, w, x, y, k, &g), a = (f->grain > 0 ? 1.2f : .95f) * f->grain;
    if (f->even != 0) { float t = (L[(size_t)y * w + x] - h - NR_THIN_DENSE) / (NR_THIN_CLEAR - NR_THIN_DENSE); t = t < 0 ? 0 : t > 1 ? 1 : t; a -= f->even * NR_THIN * t * t * (3 - 2 * t); }
    d += fmaxf(a, -.95f) * (1 - g) * h; }
  return d; }

/* ---- full size: strips of rows, with reusable per-worker scratch memory (zero per-strip malloc) ---- */
enum { STRIP = 48, EDGE = 3, ROOM = 10 };
typedef struct { float *f, *L, *H, *acc, *c, *l; } WBuf;
typedef struct { const NRDevelop *d; const NRPlan *p; void *out; volatile float *done; int w, h, strips; atomic_int ready, bad; float g[EDGE + 1]; WBuf wb[16]; } Dev;
/* one row of the unturned result in camera colour. Fractional edges are weighted, so any size is exact */
static void row(const Dev *v, int y, float *o, float *acc) { const NRDevelop *d = v->d; int cw = d->crop[2], ch = d->crop[3], w = v->w; const float *s = d->scale;
  if (w == cw && v->h == ch) { const uint16_t *q = d->px + 4 * ((size_t)(d->crop[1] + y) * d->w + d->crop[0]); for (int x = 0; x < w; x++, q += 4, o += 3) { o[0] = q[0] * s[0]; o[1] = q[1] * s[1]; o[2] = q[2] * s[2]; } return; }
  float fy = (float)ch / (float)v->h, fx = (float)cw / (float)w, y0 = y * fy, y1 = y0 + fy; memset(acc, 0, sizeof(float) * 3 * w);
  for (int j = (int)y0; j < ch && j < y1; j++) { float wy = fminf((float)(j + 1), y1) - fmaxf((float)j, y0); if (wy <= 0) continue; const uint16_t *q = d->px + 4 * ((size_t)(d->crop[1] + j) * d->w + d->crop[0]); for (int x = 0; x < w; x++) { float x0 = x * fx, x1 = x0 + fx, r = 0, g = 0, b = 0; for (int k = (int)x0; k < cw && k < x1; k++) { float wx = fminf((float)(k + 1), x1) - fmaxf((float)k, x0); if (wx <= 0) continue; const uint16_t *z = q + 4 * k; r += wx * z[0]; g += wx * z[1]; b += wx * z[2]; } acc[3 * x] += wy * r; acc[3 * x + 1] += wy * g; acc[3 * x + 2] += wy * b; } }
  float n = 1.f / (fx * fy); float ns0 = n * s[0], ns1 = n * s[1], ns2 = n * s[2]; for (int x = 0; x < w; x++) { o[3 * x] = acc[3 * x] * ns0; o[3 * x + 1] = acc[3 * x + 1] * ns1; o[3 * x + 2] = acc[3 * x + 2] * ns2; } }
static void strip(void *x, int i, int wk) { Dev *v = x; const NRDevelop *d = v->d; int w = v->w, h = v->h, y0 = i * STRIP, y1 = y0 + STRIP < h ? y0 + STRIP : h, sh = d->sharpen > 0, a = sh && y0 > EDGE ? y0 - EDGE : sh ? 0 : y0, z = sh ? (y1 + EDGE < h ? y1 + EDGE : h) : y1, rows = z - a;
  WBuf *wb = &v->wb[wk & 15]; int maxr = STRIP + 2 * EDGE;
  if (!wb->f) { wb->f = malloc(sizeof(float) * 3 * w * maxr); wb->acc = malloc(sizeof(float) * 3 * w); if (sh) { wb->L = malloc(sizeof(float) * w * maxr); wb->H = malloc(sizeof(float) * w * maxr); } }
  float *f = wb->f, *L = wb->L, *H = wb->H, *acc = wb->acc;
  if (!f || !acc || (sh && (!L || !H))) { v->bad = 1; return; }
  const NRFinish *F = v->p->fin; float *lum = 0; const int own = d->area[2] > 0 && d->area[3] > 0; const float ax = own ? d->area[0] : 0, ay = own ? d->area[1] : 0, aw = own ? d->area[2] : d->w, ah = own ? d->area[3] : d->h; int fa = 0, pad = ROOM, lw = w + 2 * ROOM + 1; float rad = 0, clump = 0;
  if (F && (F->sharp != 0 || F->grain != 0 || F->even != 0)) {                                 // brightness of these rows and a few around them, with a margin on all sides
    rad = F->radius * w / d->crop[2]; if (rad > ROOM - 1.5f) rad = ROOM - 1.5f; clump = NR_CLUMP * w / d->crop[2]; if (clump > ROOM - 1.5f) clump = ROOM - 1.5f; int fz = z + ROOM + 1; fa = a - ROOM;
    if (!wb->c) wb->c = malloc(sizeof(float) * 3 * w); if (!wb->l) wb->l = malloc(sizeof(float) * lw * (maxr + 2 * ROOM + 1));
    if (!wb->c || !wb->l) { v->bad = 1; return; }
    lum = wb->l; for (int y = fa; y < fz; y++) { float *l = lum + (size_t)lw * (y - fa); int q = y < 0 ? 0 : y >= h ? h - 1 : y; if (q != y && y > fa && y >= h) { memcpy(l, l - lw, sizeof(float) * lw); continue; } row(v, q, wb->c, acc); for (int k = 0; k < w; k++) l[k + pad] = lg(F, wb->c + 3 * k); for (int k = 0; k < pad; k++) l[k] = l[pad]; for (int k = w + pad; k < lw; k++) l[k] = l[w + pad - 1]; } }
  for (int y = a; y < z; y++) { float *r = f + (size_t)3 * w * (y - a); row(v, y, r, acc);
    if (F) for (int k = 0; k < w; k++) shine(F, (d->crop[0] - ax + (k + .5f) * d->crop[2] / w) / aw, (d->crop[1] - ay + (y + .5f) * d->crop[3] / h) / ah, lum ? lum[(size_t)lw * (y - fa) + k + pad] : lg(F, r + 3 * k), lum ? fine(F, lum, lw, k + pad, y - fa, rad, clump) : 0, r + 3 * k);
    for (int k = 0; k < w; k++) { float t[3]; one(v->p, r + 3 * k, t); space(t, d->M, d->curve, r + 3 * k); } }
  if (sh) { const float *g = v->g; for (size_t k = 0; k < (size_t)w * rows; k++) L[k] = .25f * f[3 * k] + .6f * f[3 * k + 1] + .15f * f[3 * k + 2];
    for (int y = 0; y < rows; y++) { const float *l = L + (size_t)w * y; float *o = H + (size_t)w * y;
      for (int k = 0; k < EDGE && k < w; k++) { float s = g[0] * l[k]; for (int e = 1; e <= EDGE; e++) s += g[e] * (l[k - e < 0 ? 0 : k - e] + l[k + e >= w ? w - 1 : k + e]); o[k] = s; }
      for (int k = EDGE; k < w - EDGE; k++) { o[k] = g[0] * l[k] + g[1] * (l[k - 1] + l[k + 1]) + g[2] * (l[k - 2] + l[k + 2]) + g[3] * (l[k - 3] + l[k + 3]); }
      for (int k = (w - EDGE > EDGE ? w - EDGE : EDGE); k < w; k++) { float s = g[0] * l[k]; for (int e = 1; e <= EDGE; e++) s += g[e] * (l[k - e < 0 ? 0 : k - e] + l[k + e >= w ? w - 1 : k + e]); o[k] = s; } } }
  for (int y = y0; y < y1; y++) { float *r = f + (size_t)3 * w * (y - a); for (int k = 0; k < w; k++) { float *t = r + 3 * k; if (sh) { const float *g = v->g; int m = y - a; float s = g[0] * H[(size_t)w * m + k]; for (int e = 1; e <= EDGE; e++) { int u = m - e < 0 ? 0 : m - e, q = m + e >= rows ? rows - 1 : m + e; s += g[e] * (H[(size_t)w * u + k] + H[(size_t)w * q + k]); }
        float q = L[(size_t)w * m + k] - s, lim = .12f; q = d->sharpen * (q > lim ? lim : q < -lim ? -lim : q); for (int c = 0; c < 3; c++) t[c] = cl(t[c] + q); }
      size_t at; switch (d->rot & 3) { case 0: at = (size_t)y * w + k; break; case 1: at = (size_t)k * h + (h - 1 - y); break; case 2: at = (size_t)(h - 1 - y) * w + (w - 1 - k); break; default: at = (size_t)(w - 1 - k) * h + y; } store(t, d->bits, d->stride, v->out, at); } }
  if (v->done) *v->done = (float)(atomic_fetch_add(&v->ready, 1) + 1) / v->strips; }
int nr_develop(const NRDevelop *d, const NRPlan *p, void *out, volatile float *done) { pthread_once(&once, init); int t = d->rot & 1; Dev v = {.d = d, .p = p, .out = out, .done = done, .w = t ? d->H : d->W, .h = t ? d->W : d->H}; v.strips = (v.h + STRIP - 1) / STRIP; double s = 0, sg = .85; for (int e = 0; e <= EDGE; e++) { v.g[e] = (float)exp(-e * e / (2 * sg * sg)); s += (e ? 2 : 1) * v.g[e]; } for (int e = 0; e <= EDGE; e++) v.g[e] /= (float)s; nr_parallel(v.strips, strip, &v); for (int i = 0; i < 16; i++) { free(v.wb[i].f); free(v.wb[i].L); free(v.wb[i].H); free(v.wb[i].acc); free(v.wb[i].c); free(v.wb[i].l); } return !v.bad; }

int nr_histogram(const NRPlan *p, const uint16_t *im, int w, int h, const float crop[4], const float M[9], int curve, unsigned out[1024], unsigned clip[6]) {
  memset(out, 0, sizeof(unsigned) * 1024); memset(clip, 0, sizeof(unsigned) * 6); if (!im || w < 1 || h < 1) return 0;
  int x0 = (int)(cl(crop[0]) * w), y0 = (int)(cl(crop[1]) * h), cw = (int)(cl(crop[2]) * w) - x0, ch = (int)(cl(crop[3]) * h) - y0; if (cw < 1 || ch < 1) return 0;
  int S = cw > ch ? cw : ch, W = S > 420 ? cw * 420 / S : cw, H = S > 420 ? ch * 420 / S : ch; if (W < 1) W = 1; if (H < 1) H = 1; size_t n = (size_t)W * H;
  float *t = malloc(n * 12); if (!t) return 0;
  // single pixels, not averages: averages would hide small burnt-out places
  pthread_once(&once, init); for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) { const uint16_t *q = im + 4 * ((size_t)(y0 + (int)((int64_t)y * ch / H)) * w + x0 + (int)((int64_t)x * cw / W)); float *o = t + 3 * ((size_t)y * W + x); for (int c = 0; c < 3; c++) o[c] = h2f(q[c]); }
  float place[4] = {(float)x0 / w, (float)y0 / h, (float)(x0 + cw) / w, (float)(y0 + ch) / h}; if (p->fin) nr_finish_part(p->fin, t, W, H, place);
  nr_render(p, t, t, n);
  for (size_t i = 0; i < n; i++) { float v[3]; int b[3]; space(t + 3 * i, M, curve, v); for (int c = 0; c < 3; c++) { b[c] = (int)(cl(v[c]) * 255.f + .5f); out[256 * c + b[c]]++; if (b[c] == 0) clip[c]++; if (b[c] == 255) clip[3 + c]++; } out[768 + (int)(.2126f * b[0] + .7152f * b[1] + .0722f * b[2] + .5f)]++; }
  free(t); return (int)n; }

typedef struct { const uint16_t *px; int w, h; const float *s; const int *c; uint16_t *o; } Half;
static void halfrow(void *x, int y, int wk) { (void)wk; Half *v = x; const uint16_t *a = v->px + 4 * ((size_t)(y + v->c[1]) * v->w + v->c[0]); uint16_t *o = v->o + 4 * (size_t)y * v->c[2]; float s0 = v->s[0], s1 = v->s[1], s2 = v->s[2]; for (int i = 0; i < v->c[2]; i++, a += 4, o += 4) { o[0] = f2h(a[0] * s0); o[1] = f2h(a[1] * s1); o[2] = f2h(a[2] * s2); o[3] = 0x3C00; } }
uint16_t *nr_full_half(const uint16_t *px, int w, const float s[3], const int c[4]) { Half v = {px, w, 0, s, c, malloc((size_t)c[2] * c[3] * 8)}; if (v.o) nr_parallel(c[3], halfrow, &v); return v.o; }

/* A colour profile for a finished file, so that other programs show the colours nr_space wrote. M: linear ProPhoto -> that space, NULL for ProPhoto itself. */
static void be(uint8_t *p, uint32_t v) { p[0] = (uint8_t)(v >> 24); p[1] = (uint8_t)(v >> 16); p[2] = (uint8_t)(v >> 8); p[3] = (uint8_t)v; }
static void fix(uint8_t *p, double v) { be(p, (uint32_t)(int32_t)lrint(v * 65536)); }
int nr_icc(const float M[9], int curve, const char *name, uint8_t out[NR_ICC]) {
  static const double X[9] = {.7976749, .1351917, .0313534, .2880402, .7118741, .0000857, 0, 0, .8252100};   // linear ProPhoto -> XYZ under D50
  double I[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1};
  if (M) {
    double a = M[0], b = M[1], c = M[2], d = M[3], e = M[4], f = M[5], g = M[6], h = M[7], i = M[8], q = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g);
    if (!(fabs(q) > 1e-9)) return 0;
    const double r[9] = {e * i - f * h, c * h - b * i, b * f - c * e, f * g - d * i, a * i - c * g, c * d - a * f, d * h - e * g, b * g - a * h, a * e - b * d};
    for (int k = 0; k < 9; k++) I[k] = r[k] / q;
  }
  enum { K = 1024 };
  static const char tag[9][5] = {"desc", "cprt", "wtpt", "rXYZ", "gXYZ", "bXYZ", "rTRC", "gTRC", "bTRC"};
  int n = name ? (int)strlen(name) : 0, at = 128 + 4 + 9 * 12; if (n > 40) n = 40;
  memset(out, 0, NR_ICC); be(out + 128, 9);
  for (int k = 0; k < 9; k++) {
    uint8_t *t = out + 132 + 12 * k, *p = out + at; int size;
    if (k == 0) { memcpy(p, "desc", 4); be(p + 8, (uint32_t)n + 1); if (n) memcpy(p + 12, name, (size_t)n); size = 12 + n + 1 + 78; }
    else if (k == 1) { memcpy(p, "text\0\0\0\0No copyright", 21); size = 21; }
    else if (k < 6) { memcpy(p, "XYZ ", 4); for (int j = 0; j < 3; j++) { double v = 0; if (k == 2) v = j == 0 ? .9642 : j == 1 ? 1 : .8249; else for (int m = 0; m < 3; m++) v += X[3 * j + m] * I[3 * m + k - 3]; fix(p + 8 + 4 * j, v); } size = 20; }
    else if (k == 6) { memcpy(p, "curv", 4); be(p + 8, K); for (int j = 0; j < K; j++) { double x = j / (K - 1.), y = curve == 0 ? dec(x) : curve == 1 ? pow(x, 2.2) : dec_romm(x); int v = (int)lrint(y * 65535); p[12 + 2 * j] = (uint8_t)(v >> 8); p[13 + 2 * j] = (uint8_t)v; } size = 12 + 2 * K; }
    else { memcpy(t, tag[k], 4); memcpy(t + 4, out + 132 + 12 * 6 + 4, 8); continue; }   // the same curve for all three
    memcpy(t, tag[k], 4); be(t + 4, (uint32_t)at); be(t + 8, (uint32_t)size); at += (size + 3) & ~3;
  }
  static const uint8_t day[12] = {7, 234, 0, 1, 0, 1, 0, 0, 0, 0, 0, 0};
  be(out, (uint32_t)at); be(out + 8, 0x02400000); memcpy(out + 12, "mntrRGB XYZ ", 12); memcpy(out + 24, day, 12); memcpy(out + 36, "acsp", 4); fix(out + 68, .9642); fix(out + 72, 1); fix(out + 76, .8249);
  return at;
}
