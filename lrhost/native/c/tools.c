// The darkroom tools of 4.0. Two kinds:
//  - colour (Shadows, Whites, Blacks, curves, colour mixer, vibrance): one colour in, one colour out. nf_colour calls them, so they end up in the
//    one colour table every renderer already uses, and preview and file cannot differ.
//  - light (dodge and burn, vignette, clarity, contrast mask, sharpness, grain): change how much light falls through the film at one place, before
//    the colour table, as under an enlarger. Colours therefore stay as true as after a change of exposure. See NRFinish in native.h.
#include "film.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>
static const float LUMA[3] = {.2126f, .7152f, .0722f};
static inline float cl(float x, float a, float b) { return !(x >= a) ? a : x > b ? b : x; }
static inline float enc(float x) { return x <= .0031308f ? 12.92f * x : 1.055f * powf(x, 1 / 2.4f) - .055f; }
static inline float dec(float x) { return x <= .04045f ? x / 12.92f : powf((x + .055f) / 1.055f, 2.4f); }
static inline float luma(const float *o) { return o[0] * LUMA[0] + o[1] * LUMA[1] + o[2] * LUMA[2]; }
static inline float smooth(float a, float b, float x) { x = cl((x - a) / (b - a), 0, 1); return x * x * (3 - 2 * x); }

/* ---- text ---- */
static int numbers(const char *s, float *v, int most) {
  int n = 0; while (n < most) { char *e; double x = strtod(s, &e); if (e == s || !(fabs(x) < 1e4)) return -1; v[n++] = (float)x; s = e; if (*s != ',') break; s++; }
  return *s == 0 || *s == ';' ? n : -1;
}
/* a smooth curve through the points that never swings past them (Fritsch and Carlson) */
static void slopes(NFTools *t, int k) {
  const float *x = t->x[k], *y = t->y[k]; float *m = t->slope[k], d[NF_POINTS]; int n = t->n[k];
  for (int i = 0; i + 1 < n; i++) d[i] = (y[i + 1] - y[i]) / (x[i + 1] - x[i]);
  m[0] = d[0]; m[n - 1] = d[n - 2];
  for (int i = 1; i + 1 < n; i++) { float a = x[i] - x[i - 1], b = x[i + 1] - x[i], u = 2 * b + a, v = b + 2 * a; m[i] = d[i - 1] * d[i] <= 0 ? 0 : (u + v) / (u / d[i - 1] + v / d[i]); }
}
int nf_tools(NFTools *t, const char *s) {
  memset(t, 0, sizeof *t); t->radius = 3; t->middle = .5f;
  if (!s || !*s) return 1;
  static const char *const one[] = {"vibrance", "vignette", "middle", "clarity", "mask", "sharp", "radius", "grain", "even"};
  static const float low[] = {-1, -1, 0, -1, -1, 0, 1, -1, 0}, high[] = {1, 1, 1, 1, 1, 1, 8, 1, 1};
  float *const to[] = {&t->vibrance, &t->vignette, &t->middle, &t->clarity, &t->mask, &t->sharp, &t->radius, &t->grain, &t->even};
  static const char *const curve[] = {"curve", "red", "green", "blue"};
  if (s[0] != '1' || (s[1] && s[1] != ';')) goto bad;                           // a later format is left alone
  t->on = 1; s++;
  while (*s == ';') {
    const char *k = ++s; size_t n = strcspn(k, "=;"); if (!*k) break;
    if (k[n] != '=') goto bad;
    const char *a = k + n + 1; float v[2 * NF_POINTS + 1]; int m, known = 0; s = a + strcspn(a, ";");
#define IS(w) (strlen(w) == n && !memcmp(k, w, n))
    if (IS("tone")) { if (numbers(a, v, 1) != 1) goto bad; t->tone = (int)v[0]; continue; }
    if (IS("mix")) { if (numbers(a, v, 24) != 24) goto bad; for (int i = 0; i < 24; i++) t->mix[i / 3][i % 3] = cl(v[i], -1, 1); continue; }
    if (IS("light")) {
      if (t->lights >= NF_LIGHTS || (m = numbers(a, v, 9)) != 9 || v[0] < 1 || v[0] > 3) goto bad;
      NFLight *l = &t->light[t->lights++]; l->kind = (int)v[0]; l->x = cl(v[1], -1, 2); l->y = cl(v[2], -1, 2); l->x2 = cl(v[3], -1, 3); l->y2 = cl(v[4], -1, 3); l->feather = cl(v[5], 0, 1);
      l->exposure = cl(v[6], -3, 3); l->warmth = cl(v[7], -1, 1); l->tint = cl(v[8], -1, 1); continue;
    }
    for (int i = 0; i < 4 && !known; i++) if (IS(curve[i])) {
      known = 1; m = numbers(a, v, 2 * NF_POINTS); if (m < 4 || m % 2) goto bad;
      for (int j = 0; j < m / 2; j++) { t->x[i][j] = cl(v[2 * j], 0, 1); t->y[i][j] = cl(v[2 * j + 1], 0, 1); if (j && t->x[i][j] < t->x[i][j - 1] + .001f) goto bad; }
      t->n[i] = m / 2; slopes(t, i);
    }
    for (size_t i = 0; i < sizeof one / sizeof *one && !known; i++) if (IS(one[i])) { known = 1; if (numbers(a, v, 1) != 1) goto bad; *to[i] = cl(v[0], low[i], high[i]); }
#undef IS
    // a word this version does not know is skipped
  }
  if (*s) goto bad;
  return 1;
bad:
  memset(t, 0, sizeof *t); t->radius = 3; t->middle = .5f; return 0;
}
static float curve(const NFTools *t, int k, float x) {
  const float *X = t->x[k], *Y = t->y[k], *M = t->slope[k]; int n = t->n[k]; if (n < 2) return x;
  if (x <= X[0]) return Y[0];
  if (x >= X[n - 1]) return Y[n - 1];
  int i = 0; while (x > X[i + 1]) i++;
  float h = X[i + 1] - X[i], u = (x - X[i]) / h, u2 = u * u, u3 = u2 * u;
  return cl((2 * u3 - 3 * u2 + 1) * Y[i] + (u3 - 2 * u2 + u) * h * M[i] + (3 * u2 - 2 * u3) * Y[i + 1] + (u3 - u2) * h * M[i + 1], 0, 1);
}
float nf_curve(const NFTools *t, int k, float x) { return k >= 0 && k < 4 ? curve(t, k, x) : x; }
static int flat(const NFTools *t, int k) { for (int i = 0; i < t->n[k]; i++) if (fabsf(t->x[k][i] - t->y[k][i]) > 1e-4f) return 0; return t->n[k] < 2 || (t->x[k][0] < 1e-4f && t->x[k][t->n[k] - 1] > .9999f); }

/* ---- colour ---- */
/* Bring a colour that became too bright back onto the screen without a hard edge: less colourful, just as bright */
static void fit(float *o) {
  float Y = cl(luma(o), 0, 1), lo = fminf(o[0], fminf(o[1], o[2])), hi = fmaxf(o[0], fmaxf(o[1], o[2])), t = 1;
  if (hi > Y + 1e-6f) { float a = (hi - Y) / fmaxf(1 - Y, 1e-5f); if (a > .6f) { float b = a * a; b *= b; b *= b; t = 1 / sqrtf(sqrtf(sqrtf(1 + b))); } }
  if (lo < 0) t = fminf(t, Y / fmaxf(Y - lo, 1e-6f));
  if (t < 1) for (int c = 0; c < 3; c++) o[c] = Y + (o[c] - Y) * t;
  for (int c = 0; c < 3; c++) o[c] = cl(o[c], 0, 1);
}
/* Shadows, Whites and Blacks on the print itself. x: brightness on the screen's scale. Always rising, black stays reachable, white stays white unless it is taken down on purpose */
static float print_tone(float x, float shadows, float whites, float blacks) {
  if (shadows != 0) { float u = x / .58f; if (u < 1) x += (shadows > 0 ? .92f : .44f) * shadows * u * (1 - u) * (1 - u) * (1 - u * .15f); }
  if (blacks != 0) { float u = 1 - x / (blacks > 0 ? .6f : .46f); if (u > 0) { u *= u; if (blacks > 0) x += .21f * blacks * u; else x *= 1 + .94f * blacks * u; } }
  if (whites != 0) { float v = (x - .42f) / .58f; if (v > 0) { v *= v; if (whites > 0) x = 1 - (1 - x) * (1 - .62f * whites * v); else x += .115f * whites * v; } }
  return cl(x, 0, 1);
}
void nf_print_tone(const NFPhoto *p, float o[3]) {
  float s = cl(p->shadows, -1, 1), w = cl(p->whites, -1, 1), b = cl(p->blacks, -1, 1); if (s == 0 && w == 0 && b == 0) return;
  float Y = fmaxf(luma(o), 0), y = enc(Y), z = dec(print_tone(y, s, w, b)), k = z / fmaxf(Y, 1e-6f);
  if (k > 6) k = 6;                                                            // what is lifted out of pure black is grey
  float rest = z - Y * k; for (int c = 0; c < 3; c++) o[c] = o[c] * k + rest;
  fit(o);
}
static float to_lab(const float *o, float *a, float *b) {
  float r = fmaxf(o[0], 0), g = fmaxf(o[1], 0), B = fmaxf(o[2], 0), l = cbrtf(.4122214708f * r + .5363325363f * g + .0514459929f * B), m = cbrtf(.2119034982f * r + .6806995451f * g + .1073969566f * B), s = cbrtf(.0883024619f * r + .2817188376f * g + .6299787005f * B);
  *a = 1.9779984951f * l - 2.4285922050f * m + .4505937099f * s; *b = .0259040371f * l + .7827717662f * m - .8086757660f * s; return .2104542553f * l + .7936177850f * m - .0040720468f * s;
}
static void from_lab(float L, float a, float b, float *o) {
  float l = L + .3963377774f * a + .2158037573f * b, m = L - .1055613458f * a - .0638541728f * b, s = L - .0894841775f * a - 1.2914855480f * b; l *= l * l; m *= m * m; s *= s * s;
  o[0] = 4.0767416621f * l - 3.3077115913f * m + .2309699292f * s; o[1] = -1.2684380046f * l + 2.6097574011f * m - .3413193965f * s; o[2] = -.0041960863f * l - .7034186147f * m + 1.7076147010f * s;
}
/* where the eight colours lie on the colour circle, in degrees */
static const float HUE[9] = {25, 55, 103, 145, 195, 255, 300, 345, 385};
static void mixer(const NFTools *t, float *o) {
  int any = t->vibrance != 0; for (int i = 0; i < 24 && !any; i++) any = t->mix[i / 3][i % 3] != 0;
  if (!any) return;
  float a, b, L = to_lab(o, &a, &b), C = hypotf(a, b); if (C < 1e-5f) return;
  float h = atan2f(b, a) * 57.29578f; if (h < HUE[0]) h += 360;
  int i = 0; while (i < 7 && h >= HUE[i + 1]) i++;
  float gap = HUE[i + 1] - HUE[i], u = cl((h - HUE[i]) / gap, 0, 1); const float *A = t->mix[i], *B = t->mix[(i + 1) & 7];
  // each colour turns towards its neighbour, never past it
  float ga = A[0] > 0 ? gap : HUE[i ? i : 8] - HUE[i ? i - 1 : 7], gb = B[0] < 0 ? gap : (i == 7 ? HUE[1] - HUE[0] : HUE[i + 2 > 8 ? 8 : i + 2] - HUE[i + 1]);
  float turn = .48f * ((1 - u) * A[0] * ga + u * B[0] * gb), sat = (1 - u) * A[1] + u * B[1], lum = (1 - u) * A[2] + u * B[2];
  float z = C * C / (C * C + .02f * .02f);                                     // greys have no colour to change
  float k = 1 + sat * z;
  if (t->vibrance != 0) { float skin = fabsf(remainderf(h - 55, 360)) / 32; skin = skin < 1 ? (1 - skin * skin) * .55f : 0; k *= 1 + .9f * t->vibrance * z * (1 - smooth(.04f, .26f, C)) * (t->vibrance > 0 ? 1 - skin : 1); }
  float c = C * fmaxf(k, 0), full = C / (C + .05f); h = (h + turn * z) / 57.29578f; L *= 1 + .38f * lum * full;
  if (lum > 0) L = fminf(L, 1);
  from_lab(L, c * cosf(h), c * sinf(h), o); fit(o);
}
void nf_print_colour(const NFTools *t, int bw, float o[3]) {
  if (!bw) mixer(t, o);
  int any = 0; for (int k = 0; k < 4; k++) any |= !flat(t, k) << k;
  if (!any) return;
  float e[3]; for (int c = 0; c < 3; c++) e[c] = enc(cl(o[c], 0, 1));
  if (any & 1) {                                                               // the hue stays: largest and smallest follow the curve, the middle one keeps its place between them
    float M = fmaxf(e[0], fmaxf(e[1], e[2])), m = fminf(e[0], fminf(e[1], e[2])), fM = curve(t, 0, M), fm = curve(t, 0, m), q = M - m > 1e-6f ? (fM - fm) / (M - m) : 0;
    for (int c = 0; c < 3; c++) e[c] = fm + (e[c] - m) * q;
  }
  for (int c = 0; c < 3; c++) { if (any >> (c + 1) & 1) e[c] = curve(t, c + 1, e[c]); o[c] = dec(cl(e[c], 0, 1)); }
}

/* ---- light ---- */
#define L2(x) (log2f(fmaxf(x, 1e-4f)))
static const float SEE[3] = {.3f, .6f, .1f};
void nr_finish_free(NRFinish *f) { if (f) { free(f->light); free(f->base); free(f); } }
/* mean over a square of 2 r + 1, clipped at the edges */
static void box(float *v, int w, int h, int r, float *t) {
  for (int pass = 0; pass < 2; pass++) {
    int n = pass ? h : w, m = pass ? w : h;
    for (int j = 0; j < m; j++) { const float *s = pass ? v + j : v + (size_t)j * w; int st = pass ? w : 1; double sum = 0; int k = 0;
      for (int i = 0; i < r && i < n; i++) { sum += s[(size_t)i * st]; k++; }
      for (int i = 0; i < n; i++) { if (i + r < n) { sum += s[(size_t)(i + r) * st]; k++; } if (i - r - 1 >= 0) { sum -= s[(size_t)(i - r - 1) * st]; k--; } t[i] = (float)(sum / k); }
      float *d = pass ? v + j : v + (size_t)j * w; for (int i = 0; i < n; i++) d[(size_t)i * st] = t[i]; } }
}
#define EDGE .16f                                               // log2 of light, squared: a step larger than its root is an edge and stays
/* Guided filter (He, Sun and Tang, 2010) of the picture by itself: smooth surroundings that stop at edges, so no halos */
static float *surroundings(const uint16_t *im, int w, int h, const float *gain, int *bw, int *bh) {
  int S = w > h ? w : h, W = S > 360 ? w * 360 / S : w, H = S > 360 ? h * 360 / S : h; if (W < 1) W = 1; if (H < 1) H = 1;
  size_t n = (size_t)W * H; float *c = malloc(n * 12), *I = malloc(n * 4), *Q = malloc(n * 4), *t = malloc(sizeof(float) * (W + H)), *o = malloc(n * 8);
  if (!c || !I || !Q || !t || !o) { free(c); free(I); free(Q); free(t); free(o); return 0; }
  nr_cut(im, w, h, 0, 0, w, h, W, H, c);
  for (size_t i = 0; i < n; i++) { float v = 0; for (int k = 0; k < 3; k++) v += SEE[k] * gain[k] * c[3 * i + k]; I[i] = L2(v); Q[i] = I[i] * I[i]; }
  int r = (W > H ? W : H) / 24; if (r < 1) r = 1;
  box(I, W, H, r, t); box(Q, W, H, r, t);
  for (size_t i = 0; i < n; i++) { float var = fmaxf(Q[i] - I[i] * I[i], 0), a = var * var / (var * var + EDGE * EDGE); Q[i] = a; I[i] *= 1 - a; }
  box(I, W, H, r, t); box(Q, W, H, r, t);
  for (size_t i = 0; i < n; i++) { o[2 * i] = Q[i]; o[2 * i + 1] = I[i]; }
  free(c); free(I); free(Q); free(t); *bw = W; *bh = H; return o;
}
NRFinish *nf_finish(const NFPhoto *p, const uint16_t *im, int w, int h, const float crop[4]) {
  const NFTools *t = &p->tools; if (!t->on || w < 1 || h < 1) return 0;
  int lit = t->vignette != 0, near = t->clarity != 0 || t->mask != 0;
  for (int i = 0; i < t->lights; i++) lit |= t->light[i].exposure != 0 || t->light[i].warmth != 0 || t->light[i].tint != 0;
  if (!lit && !near && t->sharp == 0 && t->grain == 0 && t->even == 0) return 0;
  NRFinish *f = calloc(1, sizeof *f); if (!f) return 0;
  nf_bake(p, 0, f->gain, 0, 0); float stop = nf_stop(p, f->grey);
  f->sharp = t->sharp; f->grain = t->grain; f->even = t->even; f->radius = t->radius; f->clarity = t->clarity; f->mask = t->mask; f->middle = -3.3219281f * p->pivot + L2(1 / 1.25f);
  if (near && !(f->base = im ? surroundings(im, w, h, f->gain, &f->bw, &f->bh) : 0)) f->clarity = f->mask = 0;
  if (lit) {
    int S = w > h ? w : h, W = w * 256 / S, H = h * 256 / S; if (W < 2) W = 2; if (H < 2) H = 2; float *o = f->light = malloc(sizeof(float) * 3 * W * H); if (!o) { nr_finish_free(f); return 0; } f->w = W; f->h = H;
    float cx = .5f * (crop[0] + crop[2]), cy = .5f * (crop[1] + crop[3]), rx = fmaxf(.5f * (crop[2] - crop[0]), .01f), ry = fmaxf(.5f * (crop[3] - crop[1]), .01f), tall = (float)h / w, from = .15f + .7f * t->middle;
    for (int j = 0; j < H; j++) for (int i = 0; i < W; i++, o += 3) {
      float u = (i + .5f) / W, v = (j + .5f) / H, e = 0, wr = 0, ti = 0;
      if (t->vignette != 0) { float r = hypotf((u - cx) / rx, (v - cy) / ry) * .70710678f; e += 1.8f * t->vignette * smooth(from - .35f, from + .55f, r); }
      for (int k = 0; k < t->lights; k++) { const NFLight *l = &t->light[k]; float m;
        if (l->kind == 2) { float dx = l->x2 - l->x, dy = (l->y2 - l->y) * tall, q = dx * dx + dy * dy, a = q > 1e-8f ? ((u - l->x) * dx + (v - l->y) * tall * dy) / q : 0; m = 1 - smooth(0, 1, a); }
        else { float r = hypotf((u - l->x) / fmaxf(l->x2, .005f), (v - l->y) / fmaxf(l->y2, .005f)); m = 1 - smooth(fminf(1 - l->feather, .97f), 1.f + .5f * l->feather, r); if (l->kind == 3) m = 1 - m; }
        e += m * l->exposure; wr += m * l->warmth; ti += m * l->tint; }
      e = cl(e, -4, 4) * stop; const float x[3] = {e + .065f * wr + .030f * ti, e - .055f * ti, e - .085f * wr + .030f * ti};
      for (int c = 0; c < 3; c++) o[c] = -3.3219281f * (p->bw ? e : x[c]) * f->grey[c]; }
  }
  return f;
}
