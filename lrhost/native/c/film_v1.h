// Frozen rendering functions from 87e8e2b for existing, version-1 edits.
// Included only by film.c, after the shared calibration and colour helpers.
#pragma once
static inline float v1_table(const NDModel *m, float x) { // density -> light, straight in the logarithm
  const float *X = m->x, *Y = m->y; if (x <= X[1]) return Y[1] * expf((x - X[1]) * 12); /* darker than any grey that was measured: fade out, no step */ if (x >= X[ND_TAB - 1]) return Y[ND_TAB - 1];
  int a = 1, b = ND_TAB - 1; while (b - a > 1) { int c = (a + b) / 2; if (X[c] <= x) a = c; else b = c; } float t = (x - X[a]) / (X[b] - X[a]); return expf(logf(Y[a]) + t * (logf(Y[b]) - logf(Y[a])));
}
static void v1_natural(const NFPhoto *p, float *o) {
  if (p->saturation == 0 && p->skies == 0 && p->stone == 0 && p->leaves == 0) return;
  float r = fmaxf(o[0], 0), g = fmaxf(o[1], 0), b = fmaxf(o[2], 0), l = cbrtf(.4122214708f * r + .5363325363f * g + .0514459929f * b), m = cbrtf(.2119034982f * r + .6806995451f * g + .1073969566f * b), s = cbrtf(.0883024619f * r + .2817188376f * g + .6299787005f * b);
  float L = .2104542553f * l + .7936177850f * m - .0040720468f * s, a = 1.9779984951f * l - 2.4285922050f * m + .4505937099f * s, B = .0259040371f * l + .7827717662f * m - .8086757660f * s, C = hypotf(a, B), h = atan2f(B, a), z = cl(C / .03f, 0, 1);
  float sk = bump(h, -2.05f, .95f) * z, st = bump(h, .95f, .75f) * z, lf = bump(h, 2.15f, .7f) * z, turn = .30f * p->skies * sk + .28f * p->stone * st, k = 1 + p->saturation;
  k *= 1 + .5f * fabsf(p->skies) * sk * (p->skies > 0 ? 1 : 0) + .7f * p->leaves * lf; C *= fmaxf(k, 0); h += turn; a = C * cosf(h); B = C * sinf(h); L -= .03f * fmaxf(p->skies, 0) * sk;
  l = L + .3963377774f * a + .2158037573f * B; m = L - .1055613458f * a - .0638541728f * B; s = L - .0894841775f * a - 1.2914855480f * B; l *= l * l; m *= m * m; s *= s * s;
  o[0] = 4.0767416621f * l - 3.3077115913f * m + .2309699292f * s; o[1] = -1.2684380046f * l + 2.6097574011f * m - .3413193965f * s; o[2] = -.0041960863f * l - .7034186147f * m + 1.7076147010f * s; gamut(o);
}
static float v1_exp10_(float x) { return expf(2.302585093f * x); }
static void v1_nf_colour(const NFPhoto *p, const float d[3], float o[3]) {
  const NDModel *M = model(p); float X[3]; if (p->bw) { float g = .3f * d[0] + .6f * d[1] + .1f * d[2]; X[0] = X[1] = X[2] = g; } else straight(p, d, X);
  float I = (X[0] + X[1] + X[2]) / 3, u = p->range * (I - p->pivot), z;    // u: brightness around the middle of the print, in density. The plain average of the layers: the tables were made for that
  z = tanhf(u / .35f); u += .11f * p->contrast * z * (1 - .25f * z * z) + .10f * p->highlights * fmaxf(z, 0) * fmaxf(z, 0) + .12f * p->shadows * fmaxf(-z, 0) * fmaxf(-z, 0) * (1 + .5f * fmaxf(-z, 0)) ;
  float dark = cl(.5f - .5f * z, 0, 1), lite = 1 - dark, wr = p->warmth + 1.2f * p->shadowWarmth * dark * dark + 1.2f * p->highlightWarmth * lite * lite, tint = p->tint + 1.2f * p->shadowTint * dark * dark + 1.2f * p->highlightTint * lite * lite, g = M->y[ND_TAB - 1] > 0 ? .602f / 1.9f : .3f; u += p->exposure * g * .5f;
  /* warmth and tint are filters in the enlarger: they add density, so greys shift evenly at every brightness */
  if (!p->bw) { X[0] += .045f * wr + .02f * tint; X[1] -= .04f * tint; X[2] += -.06f * wr + .02f * tint; }
  float m = (X[0] + X[1] + X[2]) / 3, f[NF_FEAT]; feat(X, m, f); if (p->bw) memset(f, 0, sizeof f);
  float mix = p->look == NF_LOOK_ACCURATE ? 1 : cl(p->lookLess, 0, 1), plain[3];
  if (mix > 0) { float Lm = v1_table(M, u + .55f) / v1_table(M, .55f) * .18f; for (int c = 0; c < 3; c++) { float q = 1; for (int k = 0; k < NF_FEAT; k++) q += f[k] * M->M[k][c]; q = fmaxf(q, 0); o[c] = Lm * q * q * q; }
    gamut(o); float n = 1.45f, Y = fmaxf(o[0] * LUMA[0] + o[1] * LUMA[1] + o[2] * LUMA[2], 1e-6f), y = soft(Y, n), hp[3], mx = 0; for (int c = 0; c < 3; c++) { hp[c] = o[c] * y / Y; mx = fmaxf(mx, hp[c]); } if (mx > 1) { float t = cl((1 - y) / fmaxf(mx - y, 1e-6f), 0, 1); for (int c = 0; c < 3; c++) hp[c] = y + (hp[c] - y) * t; } for (int c = 0; c < 3; c++) o[c] = plain[c] = .6f * hp[c] + .4f * soft(o[c], n); }
  if (mix < 1) { const NDPaper *q = &ND_PAPER[p->look == NF_LOOK_FUJI]; float D[3]; int fam = (p->model < 0 ? 0 : p->model) % 3;
    /* greys are printed neutral, as a lab does by calibrating its printer; colours then go through the paper's own three curves */
    float g0 = cl((-u * q->slope * .78f + 1.3f) / 2.6f * (ND_H - 1), 0, ND_H - 1.001f); int gi = (int)g0; g0 -= gi;
    for (int c = 0; c < 3; c++) { float H = q->cal[gi][c] + (q->cal[gi + 1][c] - q->cal[gi][c]) * g0; for (int k = 0; k < NF_FEAT; k++) H += .78f * f[k] * q->P[fam][k][c]; float x = cl((H + 2.2f) / 4.4f * (ND_C - 1), 0, ND_C - 1.001f); int i = (int)x; D[c] = q->cur[i][c] + (q->cur[i + 1][c] - q->cur[i][c]) * (x - i); }
    o[0] = o[1] = o[2] = 0; for (int i = 0; i < ND_WL; i++) { float T = expf(-2.302585093f * (q->dye[i][0] * D[0] + q->dye[i][1] * D[1] + q->dye[i][2] * D[2])); for (int c = 0; c < 3; c++) o[c] += T * q->rgb[i][c]; } for (int c = 0; c < 3; c++) o[c] /= q->white; gamut(o); if (mix > 0) for (int c = 0; c < 3; c++) o[c] += mix * (plain[c] - o[c]); }
  if (!p->bw) v1_natural(p, o); else if (wr != 0 || tint != 0) { // toning: the silver changes colour, the bare paper stays white and nothing gets lighter or darker
    float Y = o[0] * LUMA[0] + o[1] * LUMA[1] + o[2] * LUMA[2], a = 1.8f * (1 - Y * Y), t[3] = {v1_exp10_(a * (.045f * wr + .02f * tint)), v1_exp10_(-a * .04f * tint), v1_exp10_(a * (-.06f * wr + .02f * tint))}, y = t[0] * LUMA[0] + t[1] * LUMA[1] + t[2] * LUMA[2]; for (int c = 0; c < 3; c++) o[c] = Y * t[c] / y; }
  if (p->whites != 0) { float k = 1 + .3f * p->whites * (o[0] * LUMA[0] + o[1] * LUMA[1] + o[2] * LUMA[2]); for (int c = 0; c < 3; c++) o[c] *= k; } float bk = .02f * p->blacks; for (int c = 0; c < 3; c++) o[c] = cl(bk > 0 ? bk + o[c] * (1 - bk) : (o[c] + bk * (1 - o[c])) , 0, 1);
}
