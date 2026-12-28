// Full colour from an X-Trans sensor for camera-scanned film. The usual methods guess the missing colours by following edges, and leave the scan as soft as the lens made it:
// this close, f/8 to f/11 is really f/13 to f/18, and diffraction takes a third of the fine contrast. Film scans are softer than the sensor, so nothing has to be guessed:
// one weighted sum of the 7 x 7 pixels around each place gives its three colours and takes out the blur at once. The weights were fitted on simulated scans with a known answer (xfilm_data.h);
// in flat parts they add up to exactly the colour that is there. Where a difference between pixels is no bigger than noise and grain, less of the blur is taken out. How and why: docs/COLOUR-RESEARCH.md
#include "native.h"
#include "xfilm_data.h"
#include <math.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#define BH 48
#define E 3
#define R restrict
typedef struct { const uint16_t *raw; int pitch, w, h, n; float black[6][6], mul[6][6], gain[12][12], mix, green; uint16_t *out; float *buf[16], W[2][36][3][49]; volatile int bad; int hot, *at; uint16_t *v; } XFJob;
static inline int within(int x, int n) { return x < 0 ? x + (5 - x) / 6 * 6 : x >= n ? x - (x - n + 6) / 6 * 6 : x; }   // outside the sensor: the nearest place with the same colour
/* Pixels of one colour are not all equally sensitive: greens that stand alone differ from greens in squares, and focus pixels repeat every 12. Measured from the scan itself, where the picture averages out */
typedef struct { const uint16_t *raw; int pitch, w, h; const unsigned char (*cfa)[6]; const unsigned (*black)[6]; unsigned white; double sum[16][148]; } Even;
static void evenrow(void *x, int by, int worker) { Even *v = x; double *s = v->sum[worker & 15]; for (int bx = 0; bx + 12 <= v->w; bx += 12) { float t[144], m[3] = {0}, lo = 1e9f, hi = 0; int n[3] = {0}, ok = 1;
    for (int y = 0; y < 12; y++) { const uint16_t *r = v->raw + (size_t)(by * 12 + y) * v->pitch + bx; for (int c = 0; c < 12; c++) { int k = v->cfa[y % 6][c % 6]; float f = (float)r[c] - (float)v->black[y % 6][c % 6]; t[y * 12 + c] = f; m[k] += f; n[k]++; if (r[c] >= v->white * .98f) ok = 0; if (k == 1) { lo = f < lo ? f : lo; hi = f > hi ? f : hi; } } }
    for (int k = 0; k < 3; k++) m[k] /= n[k]; if (!ok || m[0] <= 2 || m[1] <= 2 || m[2] <= 2) continue; for (int k = 0; k < 3; k++) s[145 + k] += m[k]; if (m[0] < 50 || m[1] < 50 || m[2] < 50 || hi > 1.7f * lo) continue; // levels: from everything. Evening: from calm and bright parts only
    for (int y = 0; y < 12; y++) for (int c = 0; c < 12; c++) s[y * 12 + c] += t[y * 12 + c] / m[v->cfa[y % 6][c % 6]]; s[144]++; } }
void nr_even(const uint16_t *raw, int pitch, int w, int h, const unsigned char cfa[6][6], const unsigned black[6][6], unsigned white, float gain[12][12], float level[3]) {
  for (int i = 0; i < 144; i++) gain[i / 12][i % 12] = 1; level[0] = level[1] = level[2] = 1; Even *v = calloc(1, sizeof *v); if (!v) return; *v = (Even){.raw = raw, .pitch = pitch, .w = w, .h = h, .cfa = cfa, .black = black, .white = white}; nr_parallel(h / 12, evenrow, v);
  double s[148] = {0}, m[3] = {0}; int n[3] = {0}; for (int k = 0; k < 16; k++) for (int i = 0; i < 148; i++) s[i] += v->sum[k][i]; free(v); if (s[145] > 0 && s[146] > 0 && s[147] > 0) for (int k = 0; k < 3; k++) level[k] = (float)(s[145 + k] / s[146]); if (s[144] < 2000) return; // too few calm parts to tell
  for (int i = 0; i < 144; i++) { s[i] /= s[144]; int k = cfa[i / 12 % 6][i % 12 % 6]; m[k] += s[i]; n[k]++; } for (int i = 0; i < 144; i++) { int k = cfa[i / 12 % 6][i % 12 % 6]; double g = m[k] / n[k] / s[i]; if (fabs(g - 1) < .04) gain[i / 12][i % 12] = (float)g; } }
/* Faulty pixels. A weighted sum would spread one into a coloured dot. Anything real is blurred by the lens and lights up the pixels next to it as well; a faulty pixel stands alone.
   at: y * w + x, in order; v: the sensor value to use instead */
static int valid_scan(const NRSensor *s) {
  if (!s || !s->raw || s->period != 6 || s->w < 48 || s->pitch < s->w ||
      s->h < 48 || s->w > INT_MAX / s->h) return 0;
  for (int y = 0; y < 6; y++) for (int x = 0; x < 6; x++)
    if (s->cfa[y][x] >= 3) return 0;
  for (int c = 0; c < 3; c++) if (!(s->mul[c] > 0 && s->mul[c] < 1e6f)) return 0;
  return 1;
}
typedef struct { const NRSensor *S; int n[256], at[256][64]; uint16_t v[256][64]; int rows; } Hot;
static void hotrows(void *x, int b, int worker) { (void)worker; Hot *H = x; const NRSensor *S = H->S; int w = S->w, h = S->h, y1 = (b + 1) * H->rows < h ? (b + 1) * H->rows : h;
#define AT(yy, xx) ((float)S->raw[(size_t)(yy) * S->pitch + (xx)] - (float)S->black[(yy) % 6][(xx) % 6])
  for (int y = b * H->rows; y < y1; y++) { const uint16_t *r = S->raw + (size_t)y * S->pitch; for (int x0 = 6; x0 < w - 6; x0 += 512) { int x1 = x0 + 512 < w - 6 ? x0 + 512 : w - 6, any = 0;
      for (int i = x0; i < x1; i++) { int a = r[i - 6] > r[i + 6] ? r[i - 6] : r[i + 6], c = r[i - 6] < r[i + 6] ? r[i - 6] : r[i + 6]; any |= (r[i] > a + 120) | (r[i] + 120 < c); } if (!any) continue;
      for (int i = x0; i < x1; i++) { int a = r[i - 6] > r[i + 6] ? r[i - 6] : r[i + 6], c = r[i - 6] < r[i + 6] ? r[i - 6] : r[i + 6]; if (r[i] <= a + 120 && r[i] + 120 >= c) continue;
        float v = AT(y, i), q[4] = {AT(y, i - 6), AT(y, i + 6), AT(within(y - 6, h), i), AT(within(y + 6, h), i)}, lo = fminf(fminf(q[0], q[1]), fminf(q[2], q[3])), hi = fmaxf(fmaxf(q[0], q[1]), fmaxf(q[2], q[3])), mid = .5f * (q[0] + q[1] + q[2] + q[3] - lo - hi);
        if (!(v > 1.35f * hi && v > hi + 120) && !(v < .65f * lo && v < lo - 120)) continue;
        float own = S->mul[S->cfa[y % 6][i % 6]] * (v - mid), near = 0; static const int DX[4] = {-1, 1, 0, 0}, DY[4] = {0, 0, -1, 1};
        for (int k = 0; k < 4; k++) { int Y = within(y + DY[k], h), X = i + DX[k]; near += .25f * S->mul[S->cfa[Y % 6][X % 6]] * (AT(Y, X) - .25f * (AT(Y, within(X - 6, w)) + AT(Y, within(X + 6, w)) + AT(within(Y - 6, h), X) + AT(within(Y + 6, h), X))); }
        if (near / own > .2f || H->n[b] >= 64) continue; H->at[b][H->n[b]] = y * w + i; H->v[b][H->n[b]++] = (uint16_t)(mid + (float)S->black[y % 6][i % 6] + .5f); } } } }
#undef AT
int nr_hot(const NRSensor *S, int *at, uint16_t *v, int most) { if (!valid_scan(S) || !at || !v || most <= 0) return 0;
  Hot *H = calloc(1, sizeof *H); if (!H) return 0; H->S = S; H->rows = (S->h + 255) / 256; nr_parallel((S->h + H->rows - 1) / H->rows, hotrows, H);
  int n = 0; for (int b = 0; b < 256; b++) for (int i = 0; i < H->n[b] && n < most; i++) { at[n] = H->at[b][i]; v[n++] = H->v[b][i]; } free(H); return n; }
#define STEP 256
#define XF_TOP(mix) ((mix) <= .7f ? (mix) * 1.42f : .994f + .02f * ((mix) - .7f))
static inline void seven(float *R o, const float *const v[7], const float *w, int n) { const float a = w[0], b = w[1], c = w[2], d = w[3], e = w[4], f = w[5], g = w[6]; const float *R A = v[0], *R B = v[1], *R C = v[2], *R D = v[3], *R F = v[4], *R G = v[5], *R H = v[6];
  for (int i = 0; i < n; i++) o[i] += a * A[i] + b * B[i] + c * C[i] + d * D[i] + e * F[i] + f * G[i] + g * H[i]; }
static void block(void *x, int b, int worker) { XFJob *J = x; int y0 = b * BH, y1 = y0 + BH < J->h ? y0 + BH : J->h, n = J->n, w = J->w; float *B = J->buf[worker]; if (!B && !(B = J->buf[worker] = malloc(sizeof(float) * n * ((BH + 2 * E) * 6 + 7)))) { J->bad = 1; return; }
  /* sensor values, black off, white balance on, every sixth pixel together: ROW(y, p)[i] is column 6 i + p, starting one group to the left */
#define ROW(y, p) (B + (size_t)n * (((y) - y0 + E) * 6 + (p)))
  for (int y = y0 - E; y < y1 + E; y++) { int Y = within(y, J->h); const uint16_t *r = J->raw + (size_t)Y * J->pitch; for (int p = 0; p < 6; p++) { float *R o = ROW(y, p), bl = J->black[Y % 6][p], m = J->mul[Y % 6][p], g[2] = {m * J->gain[Y % 12][p], m * J->gain[Y % 12][p + 6]}; int full = w / 6;
      for (int i = 0; i + 1 < full; i += 2) { o[i + 1] = (r[6 * i + p] - bl) * g[0]; o[i + 2] = (r[6 * i + 6 + p] - bl) * g[1]; } for (int i = full & ~1; i < n - 1; i++) { int c = within(6 * i + p, w); o[i + 1] = (r[c] - bl) * g[c / 6 & 1]; } { int c = within(p - 6, w); o[0] = (r[c] - bl) * g[c / 6 & 1]; } }
    if (J->hot) { int a = 0, z = J->hot; while (a < z) { int m = (a + z) / 2; if (J->at[m] < Y * w) a = m + 1; else z = m; } for (; a < J->hot && J->at[a] < (Y + 1) * w; a++) { int c = J->at[a] - Y * w, p = c % 6; ROW(y, p)[c / 6 + 1] = (J->v[a] - J->black[Y % 6][p]) * J->mul[Y % 6][p] * J->gain[Y % 12][c % 12]; } } }
  float *T = B + (size_t)n * (BH + 2 * E) * 6, *R much = T + 6 * n; const float mix = J->mix, slope = 4 * J->green, floor_ = 300 * J->green * J->green, bright = 1 / (1100 * J->green), top = XF_TOP(mix);
  for (int y = y0; y < y1; y++) { for (int p = 0; p < 6; p++) { int q = y % 6 * 6 + p, m = (w - p + 5) / 6; memset(T, 0, sizeof(float) * n * 6);
      for (int i0 = 0; i0 < m; i0 += STEP) { int l = m - i0 < STEP ? m - i0 : STEP; for (int dy = -E; dy <= E; dy++) { const float *v[7]; for (int d = 0; d < 7; d++) { int s = p + d - E + 6; v[d] = ROW(y + dy, s % 6) + s / 6 + i0; }
          for (int c = dy == -E || dy == E ? 3 : 0; c < 6; c++) seven(T + c * n + i0, v, J->W[c / 3][q][c % 3] + (dy + E) * 7, l); } }
      /* how much blur to take out here: all of it at a clear edge, less where the difference is lost in noise, least where the scan is dark as well */
      { const float *R P = T + n, *R S = T + 4 * n; for (int i = 0; i < m; i++) { float g = P[i] > 0 ? P[i] : 0, d = S[i] - P[i], a = d * d / (d * d + slope * g + floor_), l = g * bright, low = mix * (.2f + .5f * (l > 1 ? 1 : l)); much[i] = low + (top - low) * a; } }
      uint16_t *R o = J->out + ((size_t)y * w + p) * 4; for (int c = 0; c < 3; c++) { const float *R P = T + c * n, *R S = T + (c + 3) * n; for (int i = 0; i < m; i++) { float u = P[i] > 0 ? P[i] : 0, f = u + much[i] * (S[i] - u), lo = .4f * u, hi = 2.5f * u; f = f < lo ? lo : f > hi ? hi : f; f = f > 65535 ? 65535 : f; o[24 * i + c] = (uint16_t)(int)(f + .5f); } } for (int i = 0; i < m; i++) o[24 * i + 3] = 0; } }
#undef ROW
}
/* where in our table this camera's pattern starts; 0: it is another pattern */
int nr_xfilm_place(const unsigned char cfa[6][6], int *sy, int *sx) { for (int s = 0; s < 36; s++) { int ok = 1; for (int i = 0; i < 36 && ok; i++) ok = cfa[i / 6][i % 6] == XF_CFA[(i / 6 + s / 6) % 6][(i % 6 + s % 6) % 6]; if (ok) { *sy = s / 6; *sx = s % 6; return 1; } } return 0; }
/* the weights for this scan. They were fitted with every colour at the same average level, so what one colour borrows from another is scaled to this scan's own levels */
static int weights(const NRSensor *S, const float level[3], float W[2][36][3][49]) { int sy, sx; if (S->period != 6 || S->w < 48 || S->h < 48 || !nr_xfilm_place(S->cfa, &sy, &sx)) return 0;
  for (int k = 0; k < 2; k++) for (int q = 0; q < 36; q++) for (int t = 0; t < 49; t++) { int from = S->cfa[(q / 6 + t / 7 + 3) % 6][(q % 6 + t % 7 + 3) % 6]; for (int c = 0; c < 3; c++) W[k][q][c][t] = XF[k][(q / 6 + sy) % 6 * 6 + (q % 6 + sx) % 6][c][t] / 16384.f * (c == from ? 1 : level[c] * S->mul[c] / (level[from] * S->mul[from])); } return 1; }
int nr_xfilm_setup(const NRSensor *S, float *w, float *gain) { if (!valid_scan(S) || !w || !gain) return 0;
  float g[12][12], level[3], (*W)[36][3][49] = malloc(sizeof(float) * 10584); if (!W) return 0; nr_even(S->raw, S->pitch, S->w, S->h, S->cfa, S->black, S->white, g, level);
  if (!weights(S, level, W)) { free(W); return 0; } for (int k = 0; k < 2; k++) for (int q = 0; q < 36; q++) for (int t = 0; t < 49; t++) for (int c = 0; c < 3; c++) *w++ = W[k][q][c][t]; free(W);
  for (int i = 0; i < 144; i++) gain[i] = g[i / 12][i % 12] * S->mul[S->cfa[i / 12 % 6][i % 12 % 6]]; return 1; }
int nr_xfilm(const NRSensor *S, float detail, uint16_t *out) {
  if (!valid_scan(S) || !out) return 0;
  XFJob *J = calloc(1, sizeof *J); if (!J) return 0; float level[3]; J->green = S->mul[1]; J->raw = S->raw; J->pitch = S->pitch; J->w = S->w; J->h = S->h; J->n = S->w / 6 + 4; J->out = out; J->mix = detail < 0 ? 0 : detail > 1 ? 1 : detail;
  nr_even(S->raw, S->pitch, S->w, S->h, S->cfa, S->black, S->white, J->gain, level); if (!weights(S, level, J->W)) { free(J); return 0; }
  for (int i = 0; i < 36; i++) { J->black[i / 6][i % 6] = (float)S->black[i / 6][i % 6]; J->mul[i / 6][i % 6] = S->mul[S->cfa[i / 6][i % 6]]; }
  if ((J->at = malloc(NR_HOT * sizeof(int))) && (J->v = malloc(NR_HOT * sizeof(uint16_t)))) J->hot = nr_hot(S, J->at, J->v, NR_HOT);
  nr_parallel((S->h + BH - 1) / BH, block, J); int ok = !J->bad; free(J->at); free(J->v); for (int i = 0; i < 16; i++) free(J->buf[i]); free(J); return ok; }
