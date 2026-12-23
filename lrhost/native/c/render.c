// The picture maths of web/camraw.js in C: camera colour -> profile -> curves -> film look -> chosen colour space. Rows are spread over the cores.
#include "native.h"
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
int nr_cores = 0;
typedef struct { void (*f)(void *, int, int); void *ctx; int n; atomic_int next, id; } Job;
static void *run(void *x) { Job *j = x; int w = atomic_fetch_add(&j->id, 1), i; while ((i = atomic_fetch_add(&j->next, 1)) < j->n) j->f(j->ctx, i, w); return 0; }
void nr_parallel(int n, void (*f)(void *, int, int), void *ctx) { if (!nr_cores) nr_cores = (int)sysconf(_SC_NPROCESSORS_ONLN); int k = n < nr_cores ? n : nr_cores; if (k > 16) k = 16; Job j = {f, ctx, n, 0, 0}; pthread_t t[16]; int made = 0; pthread_attr_t a; pthread_attr_init(&a); pthread_attr_setstacksize(&a, 4 << 20);
#ifdef __APPLE__
  pthread_attr_set_qos_class_np(&a, QOS_CLASS_USER_INITIATED, 0);
#endif
  for (int i = 1; i < k; i++) if (!pthread_create(&t[made], &a, run, &j)) made++; run(&j); for (int i = 0; i < made; i++) pthread_join(t[i], 0); pthread_attr_destroy(&a); }

#define TN 4096
static float HALF[65536], ENC[NR_T], DEC[NR_T], G22[NR_T], G18[NR_T], D22[NR_T], D18[NR_T]; static pthread_once_t once = PTHREAD_ONCE_INIT;
static double enc(double x) { return x <= .0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - .055; }
static double dec(double x) { return x <= .04045 ? x / 12.92 : pow((x + .055) / 1.055, 2.4); }
static void init(void) { for (int i = 0; i < 65536; i++) { int e = i >> 10 & 31, m = i & 1023; double v = e == 0 ? m * 0x1p-24 : e == 31 ? 0 : (1 + m / 1024.) * pow(2, e - 15); HALF[i] = i & 32768 ? -v : v; }
  for (int i = 0; i < NR_T; i++) { double x = i / (double)TN; if (x > 1) x = 1; ENC[i] = enc(x); DEC[i] = dec(x); G22[i] = pow(x, 1 / 2.2); G18[i] = pow(x, 1 / 1.8); D22[i] = pow(x, 2.2); D18[i] = pow(x, 1.8); } }
static inline float at(const float *t, float x) { x = x <= 0 ? 0 : x >= 1 ? TN : x * TN; int i = (int)x; return t[i] + (t[i + 1] - t[i]) * (x - i); }
static inline float cl(float x) { return x < 0 ? 0 : x > 1 ? 1 : x; }
/* the table is too coarse near black, where the curve is steep */
static inline float encf(float x) { return x < .02f ? (x <= .0031308f ? (x < 0 ? 0 : 12.92f * x) : 1.055f * powf(x, 1 / 2.4f) - .055f) : at(ENC, x); }
void nr_half(const uint16_t *in, float *out, size_t n) { pthread_once(&once, init); for (size_t i = 0; i < n; i++) out[i] = HALF[in[i]]; }

typedef struct { const uint16_t *im; int w, x0, y0, cw, ch, W, H; float *o; } Cut;
static void cutrow(void *p, int y, int wk) { Cut *c = p; int j0 = (int)((int64_t)y * c->ch / c->H), j1 = (int)((int64_t)(y + 1) * c->ch / c->H); if (j1 <= j0) j1 = j0 + 1;
  for (int x = 0; x < c->W; x++) { int k0 = (int)((int64_t)x * c->cw / c->W), k1 = (int)((int64_t)(x + 1) * c->cw / c->W); if (k1 <= k0) k1 = k0 + 1; float r = 0, g = 0, b = 0; for (int j = j0; j < j1; j++) { const uint16_t *q = c->im + 4 * ((size_t)(c->y0 + j) * c->w + c->x0 + k0); for (int k = k0; k < k1; k++, q += 4) { r += HALF[q[0]]; g += HALF[q[1]]; b += HALF[q[2]]; } } float n = 1.f / ((j1 - j0) * (k1 - k0)), *o = c->o + 3 * ((size_t)y * c->W + x); o[0] = r * n; o[1] = g * n; o[2] = b * n; } }
void nr_cut(const uint16_t *im, int w, int h, int x0, int y0, int cw, int ch, int W, int H, float *o) { pthread_once(&once, init); Cut c = {im, w, x0, y0, cw, ch, W, H, o}; if ((long)cw * ch > 60000) nr_parallel(H, cutrow, &c); else for (int y = 0; y < H; y++) cutrow(&c, y, 0); }

/* a curve that keeps the hue: applied to the largest and smallest channel, the middle one follows */
static inline void tone(const float *t, float *a) { float M = fmaxf(a[0], fmaxf(a[1], a[2])), m = fminf(a[0], fminf(a[1], a[2])), d = M - m, fM = at(t, M), fm = at(t, m), q = d > 1e-9f ? (fM - fm) / d : 0; for (int c = 0; c < 3; c++) a[c] = fm + (a[c] - m) * q; }
static void one(const NRPlan *p, const float *in, float *o) { const float *M = p->M; float e = p->e, R = fminf(in[0], p->n[0]), G = fminf(in[1], p->n[1]), B = fminf(in[2], p->n[2]), r = cl((M[0] * R + M[1] * G + M[2] * B) * e), g = cl((M[3] * R + M[4] * G + M[5] * B) * e), b = cl((M[6] * R + M[7] * G + M[8] * B) * e);
  if (p->hsv) { const float *t = p->hsv; float X = fmaxf(r, fmaxf(g, b)), d = X - fminf(r, fminf(g, b)), h = d > 0 ? (X == r ? (g - b) / d : X == g ? 2 + (b - r) / d : 4 + (r - g) / d) : 0; if (h < 0) h += 6; float sa = X > 0 ? d / X : 0, v = p->srgb ? encf(X) : X;
    float hp = h * p->H / 6; int h0 = (int)hp; float hf = hp - h0; h0 %= p->H; int h1 = (h0 + 1) % p->H; float sp = sa * (p->S - 1); int s0 = (int)sp; if (s0 > p->S - 2) s0 = p->S - 2; if (s0 < 0) s0 = 0; float sf = sp - s0, vp = v * (p->V - 1); int v0 = (int)vp; if (v0 > p->V - 2) v0 = p->V - 2; if (v0 < 0) v0 = 0; float vf = vp - v0, dh = 0, ds = 0, dv = 0; int V1 = p->V > 1;
    for (int k = 0; k < 8; k++) { float w = (k & 1 ? vf : 1 - vf) * (k & 2 ? hf : 1 - hf) * (k & 4 ? sf : 1 - sf); if (w == 0 || ((k & 1) && !V1)) continue; const float *q = t + 3 * (((size_t)(v0 + (k & 1)) * p->H + (k & 2 ? h1 : h0)) * p->S + s0 + (k >> 2)); dh += w * q[0]; ds += w * q[1]; dv += w * q[2]; }
    h = fmodf(h + dh / 60, 6); if (h < 0) h += 6; float S = cl(sa * ds), V = cl(v * dv); if (p->srgb) V = (float)dec(V); int i = (int)h; float f = h - i, P = V * (1 - S), Q = V * (1 - S * f), T = V * (1 - S * (1 - f)); switch (i % 6) { case 0: r = V; g = T; b = P; break; case 1: r = Q; g = V; b = P; break; case 2: r = P; g = V; b = T; break; case 3: r = P; g = Q; b = V; break; case 4: r = T; g = P; b = V; break; default: r = V; g = P; b = Q; } }
  float a[3] = {r, g, b}; if (p->curve) tone(p->curve, a); for (int c = 0; c < 3; c++) a[c] = encf(a[c]); if (p->main) tone(p->main, a); for (int c = 0; c < 3; c++) a[c] = at(p->rgb[c], a[c]);
  if (p->lut) { const float *gt = p->gamma == 0 ? 0 : p->gamma == 2 ? G18 : p->gamma == 3 ? G22 : ENC, *dt = p->gamma == 0 ? 0 : p->gamma == 2 ? D18 : p->gamma == 3 ? D22 : DEC; float l[3], v[3], i[3], f[3], u[3], z[3] = {0, 0, 0}; int q0[3], K = p->N; for (int c = 0; c < 3; c++) l[c] = (float)dec(a[c]);
    for (int c = 0; c < 3; c++) { v[c] = p->to[3 * c] * l[0] + p->to[3 * c + 1] * l[1] + p->to[3 * c + 2] * l[2]; i[c] = (gt ? at(gt, v[c]) : cl(v[c])) * (K - 1); q0[c] = (int)i[c]; if (q0[c] > K - 2) q0[c] = K - 2; f[c] = i[c] - q0[c]; }
    for (int k = 0; k < 8; k++) { int x = k >> 2, y = k >> 1 & 1, w = k & 1; float m = (x ? f[0] : 1 - f[0]) * (y ? f[1] : 1 - f[1]) * (w ? f[2] : 1 - f[2]); const float *q = p->lut + 3 * (((size_t)(q0[0] + x) * K + q0[1] + y) * K + q0[2] + w); for (int c = 0; c < 3; c++) z[c] += m * q[c]; }
    for (int c = 0; c < 3; c++) { float h = i[c] / (K - 1), y = cl(h + p->amount * (z[c] - h)); y = dt ? at(dt, y) : y; u[c] = p->gamut ? y + (v[c] - cl(v[c])) : y; } for (int c = 0; c < 3; c++) a[c] = encf(cl(p->from[3 * c] * u[0] + p->from[3 * c + 1] * u[1] + p->from[3 * c + 2] * u[2])); }
  if (p->sat != 1) { float y = .2880f * a[0] + .7119f * a[1] + .0001f * a[2]; for (int c = 0; c < 3; c++) a[c] = cl(y + p->sat * (a[c] - y)); }
  o[0] = a[0]; o[1] = a[1]; o[2] = a[2]; }
typedef struct { const NRPlan *p; const float *in; float *o; size_t n; } Ren; enum { CH = 8192 };
static void renpart(void *x, int i, int w) { Ren *r = x; size_t a = (size_t)i * CH, z = a + CH < r->n ? a + CH : r->n; for (; a < z; a++) one(r->p, r->in + 3 * a, r->o + 3 * a); }
void nr_render(const NRPlan *p, const float *in, float *o, size_t n) { pthread_once(&once, init); Ren r = {p, in, o, n}; int k = (int)((n + CH - 1) / CH); if (k > 3) nr_parallel(k, renpart, &r); else for (int i = 0; i < k; i++) renpart(&r, i, 0); }

static inline void space(const float *a, const float *M, int curve, float *o) { float l[3]; for (int c = 0; c < 3; c++) l[c] = at(DEC, a[c]); for (int c = 0; c < 3; c++) { float v = M ? M[3 * c] * l[0] + M[3 * c + 1] * l[1] + M[3 * c + 2] * l[2] : l[c]; o[c] = curve == 0 ? encf(v > 1 ? 1 : v) : curve == 1 ? at(G22, v) : at(G18, v); } }
static inline void store(const float *v, int bits, int stride, void *out, size_t i) { if (bits == 8) { uint8_t *o = (uint8_t *)out + i * stride; for (int c = 0; c < 3; c++) o[c] = (uint8_t)(cl(v[c]) * 255 + .5f); if (stride == 4) o[3] = 255; } else { uint16_t *o = (uint16_t *)out + i * stride; for (int c = 0; c < 3; c++) o[c] = (uint16_t)(cl(v[c]) * 65535 + .5f); if (stride == 4) o[3] = 65535; } }
void nr_space(const float *in, size_t n, const float M[9], int curve, int bits, int stride, void *out) { pthread_once(&once, init); float v[3]; for (size_t i = 0; i < n; i++) { space(in + 3 * i, M, curve, v); store(v, bits, stride, out, i); } }

/* ---- full size: strips of rows, each averaged down (if asked), developed, sharpened and written in place, so the finished picture is the only large copy ---- */
enum { STRIP = 48, EDGE = 3 };
typedef struct { const NRDevelop *d; const NRPlan *p; void *out; volatile float *done; int w, h, strips; atomic_int ready, bad; float g[EDGE + 1]; } Dev;
/* one row of the unturned result in camera colour. Fractional edges are weighted, so any size is exact */
static void row(const Dev *v, int y, float *o, double *acc) { const NRDevelop *d = v->d; int cw = d->crop[2], ch = d->crop[3], w = v->w; const float *s = d->scale;
  if (w == cw && v->h == ch) { const uint16_t *q = d->px + 4 * ((size_t)(d->crop[1] + y) * d->w + d->crop[0]); for (int x = 0; x < w; x++, q += 4, o += 3) { o[0] = q[0] * s[0]; o[1] = q[1] * s[1]; o[2] = q[2] * s[2]; } return; }
  double fy = (double)ch / v->h, fx = (double)cw / w, y0 = y * fy, y1 = y0 + fy; memset(acc, 0, sizeof(double) * 3 * w);
  for (int j = (int)y0; j < ch && j < y1; j++) { double wy = fmin(j + 1, y1) - fmax(j, y0); if (wy <= 0) continue; const uint16_t *q = d->px + 4 * ((size_t)(d->crop[1] + j) * d->w + d->crop[0]); for (int x = 0; x < w; x++) { double x0 = x * fx, x1 = x0 + fx, r = 0, g = 0, b = 0; for (int k = (int)x0; k < cw && k < x1; k++) { double wx = fmin(k + 1, x1) - fmax(k, x0); if (wx <= 0) continue; const uint16_t *z = q + 4 * k; r += wx * z[0]; g += wx * z[1]; b += wx * z[2]; } acc[3 * x] += wy * r; acc[3 * x + 1] += wy * g; acc[3 * x + 2] += wy * b; } }
  double n = 1 / (fx * fy); for (int x = 0; x < w; x++) for (int c = 0; c < 3; c++) o[3 * x + c] = (float)(acc[3 * x + c] * n * s[c]); }
static void strip(void *x, int i, int wk) { Dev *v = x; const NRDevelop *d = v->d; int w = v->w, h = v->h, y0 = i * STRIP, y1 = y0 + STRIP < h ? y0 + STRIP : h, sh = d->sharpen > 0, a = sh && y0 > EDGE ? y0 - EDGE : sh ? 0 : y0, z = sh ? (y1 + EDGE < h ? y1 + EDGE : h) : y1, rows = z - a;
  float *f = malloc(sizeof(float) * 3 * w * rows), *L = sh ? malloc(sizeof(float) * w * rows) : 0, *H = sh ? malloc(sizeof(float) * w * rows) : 0; double *acc = malloc(sizeof(double) * 3 * w); if (!f || !acc || (sh && (!L || !H))) { v->bad = 1; goto end; }
  for (int y = a; y < z; y++) { float *r = f + (size_t)3 * w * (y - a); row(v, y, r, acc); for (int k = 0; k < w; k++) { float t[3]; one(v->p, r + 3 * k, t); space(t, d->M, d->curve, r + 3 * k); } }
  if (sh) { const float *g = v->g; for (size_t k = 0; k < (size_t)w * rows; k++) L[k] = .25f * f[3 * k] + .6f * f[3 * k + 1] + .15f * f[3 * k + 2];
    for (int y = 0; y < rows; y++) { const float *l = L + (size_t)w * y; float *o = H + (size_t)w * y; for (int k = 0; k < w; k++) { float s = g[0] * l[k]; for (int e = 1; e <= EDGE; e++) s += g[e] * (l[k - e < 0 ? 0 : k - e] + l[k + e >= w ? w - 1 : k + e]); o[k] = s; } } }
  for (int y = y0; y < y1; y++) { float *r = f + (size_t)3 * w * (y - a); for (int k = 0; k < w; k++) { float *t = r + 3 * k; if (sh) { const float *g = v->g; int m = y - a; float s = g[0] * H[(size_t)w * m + k]; for (int e = 1; e <= EDGE; e++) { int u = m - e < 0 ? 0 : m - e, q = m + e >= rows ? rows - 1 : m + e; s += g[e] * (H[(size_t)w * u + k] + H[(size_t)w * q + k]); }
        float q = L[(size_t)w * m + k] - s, lim = .12f; q = d->sharpen * (q > lim ? lim : q < -lim ? -lim : q); for (int c = 0; c < 3; c++) t[c] = cl(t[c] + q); }
      size_t at; switch (d->rot & 3) { case 0: at = (size_t)y * w + k; break; case 1: at = (size_t)k * h + (h - 1 - y); break; case 2: at = (size_t)(h - 1 - y) * w + (w - 1 - k); break; default: at = (size_t)(w - 1 - k) * h + y; } store(t, d->bits, d->stride, v->out, at); } }
  if (v->done) *v->done = (float)(atomic_fetch_add(&v->ready, 1) + 1) / v->strips;
end: free(f); free(L); free(H); free(acc); }
int nr_develop(const NRDevelop *d, const NRPlan *p, void *out, volatile float *done) { pthread_once(&once, init); int t = d->rot & 1; Dev v = {.d = d, .p = p, .out = out, .done = done, .w = t ? d->H : d->W, .h = t ? d->W : d->H}; v.strips = (v.h + STRIP - 1) / STRIP; double s = 0, sg = .85; for (int e = 0; e <= EDGE; e++) { v.g[e] = (float)exp(-e * e / (2 * sg * sg)); s += (e ? 2 : 1) * v.g[e]; } for (int e = 0; e <= EDGE; e++) v.g[e] /= (float)s; nr_parallel(v.strips, strip, &v); return !v.bad; }

typedef struct { const uint16_t *px; int w, h; const float *s; const int *c; uint16_t *o; } Half;
static void halfrow(void *x, int y, int wk) { (void)wk; Half *v = x; const uint16_t *a = v->px + 4 * ((size_t)(y + v->c[1]) * v->w + v->c[0]); uint16_t *o = v->o + 4 * (size_t)y * v->c[2]; for (int i = 0; i < v->c[2]; i++, a += 4, o += 4) { for (int c = 0; c < 3; c++) { union { float f; uint32_t u; } q; q.f = a[c] * v->s[c]; if (q.f < 6.2e-5f) q.f = 6.2e-5f; o[c] = (uint16_t)((q.u >> 13) - 0x1C000); } o[3] = 0x3C00; } }
uint16_t *nr_full_half(const uint16_t *px, int w, const float s[3], const int c[4]) { Half v = {px, w, 0, s, c, malloc((size_t)c[2] * c[3] * 8)}; if (v.o) nr_parallel(c[3], halfrow, &v); return v.o; }
