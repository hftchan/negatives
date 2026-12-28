// optics.c — Production C99 implementation of sensor defect mapping, decentered 2D CA,
// rebate-only flat-field calibration, v4 physics-gated film dust/hair repair, and
// radially-adaptive HaloGuard Scan Detail (also implemented as a tiled Metal kernel).
#include "optics.h"
#include <stdatomic.h>
#include <limits.h>
#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

static inline float opt_cl(float x, float a, float b) { return x < a ? a : x > b ? b : x; }
static inline int opt_icl(int x, int a, int b) { return x < a ? a : x > b ? b : x; }
static inline int opt_within6(int x, int n) {
  return x < 0 ? x + (5 - x) / 6 * 6 : x >= n ? x - (x - n + 6) / 6 * 6 : x;
}
static int cmp_float(const void *a, const void *b) {
  float x = *(const float *)a, y = *(const float *)b;
  return (x > y) - (x < y);
}
static float quantile_f(float *v, int n, float q) {
  if (n <= 0) return 0.f;
  qsort(v, (size_t)n, sizeof(float), cmp_float);
  float p = q * (float)(n - 1);
  int i = (int)p;
  return i + 1 < n ? v[i] + (v[i + 1] - v[i]) * (p - (float)i) : v[n - 1];
}
static int solve_linear(int N, double A[8][8], const double B[8], double X[8]) {
  double M[8][9];
  for (int i = 0; i < N; i++) {
    for (int j = 0; j < N; j++) M[i][j] = A[i][j];
    M[i][N] = B[i];
  }
  for (int i = 0; i < N; i++) {
    int p = i;
    for (int r = i + 1; r < N; r++) if (fabs(M[r][i]) > fabs(M[p][i])) p = r;
    if (fabs(M[p][i]) < 1e-12) return 0;
    if (p != i) for (int j = i; j <= N; j++) { double t = M[i][j]; M[i][j] = M[p][j]; M[p][j] = t; }
    for (int r = 0; r < N; r++) if (r != i) {
      double f = M[r][i] / M[i][i];
      for (int j = i; j <= N; j++) M[r][j] -= f * M[i][j];
    }
  }
  for (int i = 0; i < N; i++) X[i] = M[i][N] / M[i][i];
  return 1;
}
static int valid_xtrans(const NRSensor *s) {
  if (!s || !s->raw || s->period != 6 || s->w < 48 || s->pitch < s->w ||
      s->h < 48 || s->w > INT_MAX / s->h) return 0;
  for (int y = 0; y < 6; y++) for (int x = 0; x < 6; x++) if (s->cfa[y][x] >= 3) return 0;
  for (int c = 0; c < 3; c++) if (!(s->mul[c] > 0.f && s->mul[c] < 1e6f)) return 0;
  return 1;
}

/* ============================================================================
 * 1. PERSISTENT ROLL-WIDE SENSOR DEFECT MAP (nr_hot_roll)
 * ============================================================================ */
#define HOT_HASH_CAP 65536u
#define HOT_HASH_MASK (HOT_HASH_CAP - 1u)

struct NRHotRoll {
  int w, h, frames;
  uint32_t key[HOT_HASH_CAP];  /* pos + 1 (0 = empty) */
  uint16_t hits[HOT_HASH_CAP];
  int32_t sign_sum[HOT_HASH_CAP];
};

NRHotRoll *nr_hot_roll_begin(int w, int h) {
  if (w < 48 || h < 48 || w > INT_MAX / h) return NULL;
  NRHotRoll *acc = (NRHotRoll *)calloc(1, sizeof(*acc));
  if (!acc) return NULL;
  acc->w = w; acc->h = h;
  return acc;
}
void nr_hot_roll_free(NRHotRoll *acc) { free(acc); }

typedef struct {
  const NRSensor *s;
  int rows;
  int n[256];
  int at[256][128];
  int8_t sgn[256][128];
} HotRollScan;

static void hot_roll_band(void *ctx, int b, int worker) {
  (void)worker;
  HotRollScan *H = (HotRollScan *)ctx;
  const NRSensor *S = H->s;
  const int w = S->w, h = S->h;
  int y0 = b * H->rows, y1 = y0 + H->rows < h ? y0 + H->rows : h;
  if (y0 < 6) y0 = 6;
  if (y1 > h - 6) y1 = h - 6;
#define SAT(yy, xx) ((float)S->raw[(size_t)(yy) * S->pitch + (xx)] - (float)S->black[(yy) % 6][(xx) % 6])
  for (int y = y0; y < y1; y++) {
    const uint16_t *r = S->raw + (size_t)y * S->pitch;
    for (int x0 = 6; x0 < w - 6; x0 += 512) {
      int x1 = x0 + 512 < w - 6 ? x0 + 512 : w - 6, any = 0;
      for (int i = x0; i < x1; i++) {
        int a = r[i - 6] > r[i + 6] ? r[i - 6] : r[i + 6];
        int c = r[i - 6] < r[i + 6] ? r[i - 6] : r[i + 6];
        any |= (r[i] > a + 55) | (r[i] + 55 < c);
      }
      if (!any) continue;
      for (int i = x0; i < x1; i++) {
        int a = r[i - 6] > r[i + 6] ? r[i - 6] : r[i + 6];
        int c = r[i - 6] < r[i + 6] ? r[i - 6] : r[i + 6];
        if (r[i] <= a + 55 && r[i] + 55 >= c) continue;
        float v = SAT(y, i);
        float q[4] = {SAT(y, i - 6), SAT(y, i + 6), SAT(y - 6, i), SAT(y + 6, i)};
        float lo = fminf(fminf(q[0], q[1]), fminf(q[2], q[3]));
        float hi = fmaxf(fmaxf(q[0], q[1]), fmaxf(q[2], q[3]));
        float mid = 0.5f * (q[0] + q[1] + q[2] + q[3] - lo - hi);
        int is_hot = (v > 1.15f * hi && v > hi + 55.f);
        int is_cold = (v < 0.80f * lo && v < lo - 55.f);
        if (!is_hot && !is_cold) continue;
        float own = S->mul[S->cfa[y % 6][i % 6]] * (v - mid);
        if (fabsf(own) < 1e-3f) continue;
        float near = 0.f;
        static const int DX[4] = {-1, 1, 0, 0}, DY[4] = {0, 0, -1, 1};
        for (int k = 0; k < 4; k++) {
          int Y = y + DY[k], X = i + DX[k];
          float nb = SAT(Y, X) - 0.25f * (SAT(Y, opt_within6(X - 6, w)) + SAT(Y, opt_within6(X + 6, w)) +
                                          SAT(opt_within6(Y - 6, h), X) + SAT(opt_within6(Y + 6, h), X));
          near += 0.25f * S->mul[S->cfa[Y % 6][X % 6]] * nb;
        }
        if (near / own > 0.25f || H->n[b] >= 128) continue;
        int idx = H->n[b]++;
        H->at[b][idx] = y * w + i;
        H->sgn[b][idx] = is_hot ? 1 : -1;
      }
    }
  }
#undef SAT
}

int nr_hot_roll_add(NRHotRoll *acc, const NRSensor *s) {
  if (!acc || !valid_xtrans(s) || s->w != acc->w || s->h != acc->h) return 0;
  HotRollScan *H = (HotRollScan *)calloc(1, sizeof(*H));
  if (!H) return 0;
  H->s = s;
  H->rows = (s->h + 255) / 256;
  nr_parallel((s->h + H->rows - 1) / H->rows, hot_roll_band, H);
  int added = 0;
  for (int b = 0; b < 256; b++) {
    for (int i = 0; i < H->n[b]; i++) {
      uint32_t key = (uint32_t)H->at[b][i] + 1u;
      uint32_t slot = (key * 2654435761u) & HOT_HASH_MASK;
      for (uint32_t probe = 0; probe < 256; probe++) {
        uint32_t idx = (slot + probe) & HOT_HASH_MASK;
        if (acc->key[idx] == 0) {
          acc->key[idx] = key;
          acc->hits[idx] = 1;
          acc->sign_sum[idx] = H->sgn[b][i];
          added++;
          break;
        }
        if (acc->key[idx] == key) {
          if (acc->hits[idx] < 65535u) acc->hits[idx]++;
          acc->sign_sum[idx] += H->sgn[b][i];
          added++;
          break;
        }
      }
    }
  }
  free(H);
  acc->frames++;
  return added;
}

typedef struct { int at; int8_t sign; } HotRec;
static int cmp_hotrec(const void *a, const void *b) {
  return ((const HotRec *)a)->at - ((const HotRec *)b)->at;
}

int nr_hot_roll_finish(NRHotRoll *acc, int min_hits, int *at, int8_t *sign, int most) {
  if (!acc || !at || most <= 0) return 0;
  if (min_hits < 2) min_hits = 2;
  HotRec *recs = (HotRec *)malloc(sizeof(HotRec) * HOT_HASH_CAP);
  if (!recs) return 0;
  int n = 0;
  for (uint32_t i = 0; i < HOT_HASH_CAP; i++) {
    if (acc->key[i] && (int)acc->hits[i] >= min_hits) {
      recs[n].at = (int)(acc->key[i] - 1u);
      recs[n].sign = acc->sign_sum[i] >= 0 ? 1 : -1;
      n++;
    }
  }
  qsort(recs, (size_t)n, sizeof(HotRec), cmp_hotrec);
  int out_n = n < most ? n : most;
  for (int i = 0; i < out_n; i++) {
    at[i] = recs[i].at;
    if (sign) sign[i] = recs[i].sign;
  }
  free(recs);
  return out_n;
}

static uint16_t hot_median_replace(const NRSensor *S, int pos) {
  int y = pos / S->w, x = pos % S->w;
  int w = S->w, h = S->h;
  float bl = (float)S->black[y % 6][x % 6];
  float q[4] = {
    (float)S->raw[(size_t)y * S->pitch + opt_within6(x - 6, w)] - bl,
    (float)S->raw[(size_t)y * S->pitch + opt_within6(x + 6, w)] - bl,
    (float)S->raw[(size_t)opt_within6(y - 6, h) * S->pitch + x] - bl,
    (float)S->raw[(size_t)opt_within6(y + 6, h) * S->pitch + x] - bl
  };
  float lo = fminf(fminf(q[0], q[1]), fminf(q[2], q[3]));
  float hi = fmaxf(fmaxf(q[0], q[1]), fmaxf(q[2], q[3]));
  float mid = 0.5f * (q[0] + q[1] + q[2] + q[3] - lo - hi) + bl;
  return (uint16_t)opt_icl((int)(mid + 0.5f), 0, 65535);
}

int nr_hot_merge(const NRSensor *s, const int *persist_at, int persist_n,
                 int *at, uint16_t *value, int most) {
  if (!valid_xtrans(s) || !at || !value || most <= 0) return 0;
  int *s_at = (int *)malloc(sizeof(int) * (size_t)most);
  uint16_t *s_val = (uint16_t *)malloc(sizeof(uint16_t) * (size_t)most);
  if (!s_at || !s_val) { free(s_at); free(s_val); return 0; }
  int sn = nr_hot(s, s_at, s_val, most);
  int max_pos = s->w * s->h;
  int i = 0, j = 0, out = 0;
  while ((i < sn || j < persist_n) && out < most) {
    while (j < persist_n && (persist_at[j] < 0 || persist_at[j] >= max_pos)) j++;
    if (i < sn && (j >= persist_n || s_at[i] < persist_at[j])) {
      at[out] = s_at[i]; value[out] = s_val[i]; out++; i++;
    } else if (j < persist_n && (i >= sn || persist_at[j] < s_at[i])) {
      at[out] = persist_at[j]; value[out] = hot_median_replace(s, persist_at[j]); out++; j++;
    } else if (i < sn && j < persist_n) {
      at[out] = s_at[i]; value[out] = s_val[i]; out++; i++; j++;
    }
  }
  free(s_at); free(s_val);
  return out;
}

/* ============================================================================
 * 2. DECENTERED 2D LATERAL CA (12-float Brown-Conrady model)
 * ============================================================================ */
typedef struct { double u, v, sx, sy, wt; int quad; } CATileObs;

static inline float ca_log(const uint16_t *rgba, int w, int y, int x, int c) {
  float v = (float)rgba[((size_t)y * w + x) * 4 + c];
  return logf(v > 25.f ? v : 25.f);
}

static float ca_samp_log(const uint16_t *rgba, int w, int h, double px, double py, int c) {
  int ix = (int)floor(px), iy = (int)floor(py);
  ix = opt_icl(ix, 0, w - 2); iy = opt_icl(iy, 0, h - 2);
  float fx = opt_cl((float)(px - ix), 0.f, 1.f), fy = opt_cl((float)(py - iy), 0.f, 1.f);
  float a00 = ca_log(rgba, w, iy, ix, c), a10 = ca_log(rgba, w, iy, ix + 1, c);
  float a01 = ca_log(rgba, w, iy + 1, ix, c), a11 = ca_log(rgba, w, iy + 1, ix + 1, c);
  return (a00 * (1.f - fx) + a10 * fx) * (1.f - fy) + (a01 * (1.f - fx) + a11 * fx) * fy;
}

typedef struct {
  const uint16_t *rgba;
  int w, h, x0, x1, y0, y1, T, step, ny, nx;
  double cx, cy, rmax;
  CATileObs *obs[2]; /* 0: R, 1: B */
  uint8_t *valid[2];
} CAFitJob;

static void ca_fit_row(void *ctx, int ry, int worker) {
  (void)worker;
  CAFitJob *J = (CAFitJob *)ctx;
  int ty = J->y0 + ry * J->step;
  int w = J->w, h = J->h, T = J->T;
  const uint16_t *im = J->rgba;
  for (int rx = 0; rx < J->nx; rx++) {
    int tx = J->x0 + rx * J->step;
    double tcX = tx + 0.5 * T, tcY = ty + 0.5 * T;
    double u = (tcX - J->cx) / J->rmax, v = (tcY - J->cy) / J->rmax;
    int quad = (tcY >= J->cy ? 2 : 0) + (tcX >= J->cx ? 1 : 0);
    double gxx = 0, gyy = 0, gxy = 0; int nEdge = 0;
    for (int y = ty + 3; y < ty + T - 3; y += 2) {
      for (int x = tx + 3; x < tx + T - 3; x += 2) {
        float gx = 0.5f * (ca_log(im, w, y, x + 1, 1) - ca_log(im, w, y, x - 1, 1));
        float gy = 0.5f * (ca_log(im, w, y + 1, x, 1) - ca_log(im, w, y - 1, x, 1));
        if (gx * gx + gy * gy > 0.0025f) { gxx += gx * gx; gyy += gy * gy; gxy += gx * gy; nEdge++; }
      }
    }
    if (nEdge < 40 || (gxx * gyy - gxy * gxy) < 1e-4 * (gxx + gyy) * (gxx + gyy)) continue;
    int tid = ry * J->nx + rx;
    for (int ci = 0; ci < 2; ci++) {
      int ch = ci == 0 ? 0 : 2;
      double sx = 0, sy = 0, meanDiff = 0; int mc = 0;
      for (int y = ty + 3; y < ty + T - 3; y += 2)
        for (int x = tx + 3; x < tx + T - 3; x += 2) { meanDiff += ca_log(im, w, y, x, ch) - ca_log(im, w, y, x, 1); mc++; }
      meanDiff /= (mc > 0 ? mc : 1);
      for (int it = 0; it < 5; it++) {
        double h00 = 1e-9, h01 = 0, h11 = 1e-9, b0 = 0, b1 = 0;
        for (int y = ty + 3; y < ty + T - 3; y += 2) {
          for (int x = tx + 3; x < tx + T - 3; x += 2) {
            float gx = 0.5f * (ca_log(im, w, y, x + 1, 1) - ca_log(im, w, y, x - 1, 1));
            float gy = 0.5f * (ca_log(im, w, y + 1, x, 1) - ca_log(im, w, y - 1, x, 1));
            if (gx * gx + gy * gy < 0.0025f) continue;
            float err = (ca_samp_log(im, w, h, x + sx, y + sy, ch) - ca_log(im, w, y, x, 1)) - (float)meanDiff;
            double wgt = 1.0 / (1.0 + (err / 0.15) * (err / 0.15));
            h00 += wgt * gx * gx; h01 += wgt * gx * gy; h11 += wgt * gy * gy;
            b0 -= wgt * err * gx; b1 -= wgt * err * gy;
          }
        }
        double det = h00 * h11 - h01 * h01;
        if (det < 1e-10) break;
        double dsx = (h11 * b0 - h01 * b1) / det, dsy = (h00 * b1 - h01 * b0) / det;
        sx += opt_cl((float)dsx, -0.8f, 0.8f);
        sy += opt_cl((float)dsy, -0.8f, 0.8f);
        if (fabs(dsx) + fabs(dsy) < 1e-3) break;
      }
      if (hypot(sx, sy) < 3.0) {
        J->obs[ci][tid] = (CATileObs){u, v, sx, sy, (double)nEdge, quad};
        J->valid[ci][tid] = 1;
      }
    }
  }
}

int nr_ca_fit(const uint16_t *rgba, int w, int h, NRCA *out) {
  if (!rgba || !out || w < 256 || h < 256) return 0;
  memset(out, 0, sizeof(*out));
  int T = 64, step = 64;
  int y0 = (int)(h * 0.08), y1 = (int)(h * 0.92) - T;
  int x0 = (int)(w * 0.08), x1 = (int)(w * 0.92) - T;
  int ny = (y1 - y0) / step + 1, nx = (x1 - x0) / step + 1;
  if (ny <= 0 || nx <= 0) return 0;
  size_t ntot = (size_t)ny * (size_t)nx;
  CAFitJob J;
  memset(&J, 0, sizeof(J));
  J.rgba = rgba; J.w = w; J.h = h; J.x0 = x0; J.x1 = x1; J.y0 = y0; J.y1 = y1;
  J.T = T; J.step = step; J.ny = ny; J.nx = nx;
  J.cx = 0.5 * w; J.cy = 0.5 * h; J.rmax = hypot(J.cx, J.cy);
  for (int ci = 0; ci < 2; ci++) {
    J.obs[ci] = (CATileObs *)calloc(ntot, sizeof(CATileObs));
    J.valid[ci] = (uint8_t *)calloc(ntot, 1);
    if (!J.obs[ci] || !J.valid[ci]) {
      free(J.obs[0]); free(J.obs[1]); free(J.valid[0]); free(J.valid[1]);
      return 0;
    }
  }
  nr_parallel(ny, ca_fit_row, &J);

  /* Measure corner R-B separation & fit 6-param Brown-Conrady decentered CA per channel */
  float *tmp = (float *)malloc(sizeof(float) * ntot * 2);
  if (tmp) {
    for (int q = 0; q < 4; q++) {
      float rx = 0, ry = 0, bx = 0, by = 0;
      for (int ci = 0; ci < 2; ci++) {
        int m = 0;
        for (size_t i = 0; i < ntot; i++) {
          if (J.valid[ci][i] && J.obs[ci][i].quad == q && hypot(J.obs[ci][i].u, J.obs[ci][i].v) > 0.62) {
            tmp[m] = (float)J.obs[ci][i].sx;
            tmp[ntot + m] = (float)J.obs[ci][i].sy;
            m++;
          }
        }
        float mx = m ? quantile_f(tmp, m, 0.5f) : 0.f;
        float my = m ? quantile_f(tmp + ntot, m, 0.5f) : 0.f;
        if (ci == 0) { rx = mx; ry = my; } else { bx = mx; by = my; }
      }
      out->corner_rb[q] = hypotf(rx - bx, ry - by);
    }
    free(tmp);
  }

  int used = 0;
  for (int ci = 0; ci < 2; ci++) {
    int cnt = 0;
    for (size_t i = 0; i < ntot; i++) if (J.valid[ci][i]) cnt++;
    if (cnt > used) used = cnt;
    if (cnt < 8) continue;
    double p[6] = {0};
    for (int it = 0; it < 6; it++) {
      double A[8][8] = {{0}}, B[8] = {0};
      for (int i = 0; i < 6; i++) A[i][i] = (i < 2 ? 1e-4 : 5e-4);
      for (size_t k = 0; k < ntot; k++) {
        if (!J.valid[ci][k]) continue;
        double u = J.obs[ci][k].u, v = J.obs[ci][k].v, r2 = u * u + v * v;
        double fx[6] = {1.0, 0.0, u, u * r2, 3.0 * u * u + v * v, 2.0 * u * v};
        double fy[6] = {0.0, 1.0, v, v * r2, 2.0 * u * v, u * u + 3.0 * v * v};
        double px = 0, py = 0;
        for (int i = 0; i < 6; i++) { px += p[i] * fx[i]; py += p[i] * fy[i]; }
        double ex = J.obs[ci][k].sx - px, ey = J.obs[ci][k].sy - py;
        double wgt = J.obs[ci][k].wt / (1.0 + (ex * ex + ey * ey) / (0.20 * 0.20));
        for (int i = 0; i < 6; i++) {
          B[i] += wgt * (fx[i] * J.obs[ci][k].sx + fy[i] * J.obs[ci][k].sy);
          for (int j = 0; j < 6; j++) A[i][j] += wgt * (fx[i] * fx[j] + fy[i] * fy[j]);
        }
      }
      double sol[8] = {0};
      if (solve_linear(6, A, B, sol)) for (int i = 0; i < 6; i++) p[i] = sol[i];
    }
    float *dst = ci == 0 ? out->r : out->b;
    for (int i = 0; i < 6; i++) dst[i] = (float)p[i];
  }
  out->tiles_used = used;
  free(J.obs[0]); free(J.obs[1]); free(J.valid[0]); free(J.valid[1]);
  /* Night scenes and bare skies have too few edges: two of twelve test scans came out worse, both with under 2,200 of the usual 4,000 places */
  return used >= 8 && (double)used * 26e6 >= 3000. * (double)w * (double)h;
}

typedef struct {
  const uint16_t *src;
  uint16_t *dst;
  int w, h;
  float cx, cy, invR;
  float r[6], b[6];
} CAApplyJob;

static inline float ca_cr(float v0, float v1, float v2, float v3, float t) {
  float t2 = t * t, t3 = t2 * t;
  return 0.5f * ((2.f * v1) + (-v0 + v2) * t +
                 (2.f * v0 - 5.f * v1 + 4.f * v2 - v3) * t2 +
                 (-v0 + 3.f * v1 - 3.f * v2 + v3) * t3);
}

static inline uint16_t ca_bicubic(const uint16_t *src, int w, int h, float sx, float sy, int ch) {
  int ix = (int)floorf(sx), iy = (int)floorf(sy);
  float fx = sx - (float)ix, fy = sy - (float)iy;
  float rows[4];
  if (ix >= 1 && ix < w - 2 && iy >= 1 && iy < h - 2) {
    for (int j = -1; j <= 2; j++) {
      const uint16_t *r = src + ((size_t)(iy + j) * w + (ix - 1)) * 4 + ch;
      rows[j + 1] = ca_cr((float)r[0], (float)r[4], (float)r[8], (float)r[12], fx);
    }
  } else {
    int xs[4] = { opt_icl(ix - 1, 0, w - 1), opt_icl(ix, 0, w - 1),
                  opt_icl(ix + 1, 0, w - 1), opt_icl(ix + 2, 0, w - 1) };
    for (int j = -1; j <= 2; j++) {
      int yy = opt_icl(iy + j, 0, h - 1);
      const uint16_t *r = src + (size_t)yy * w * 4 + ch;
      rows[j + 1] = ca_cr((float)r[xs[0] * 4], (float)r[xs[1] * 4],
                          (float)r[xs[2] * 4], (float)r[xs[3] * 4], fx);
    }
  }
  float v = ca_cr(rows[0], rows[1], rows[2], rows[3], fy);
  return (uint16_t)opt_icl((int)(v + 0.5f), 0, 65535);
}

static void ca_apply_row(void *ctx, int y, int worker) {
  (void)worker;
  CAApplyJob *J = (CAApplyJob *)ctx;
  const int w = J->w, h = J->h;
  const float *pR = J->r, *pB = J->b;
  const float v = ((float)y - J->cy) * J->invR, v2 = v * v;
  const uint16_t *in = J->src + (size_t)y * w * 4;
  uint16_t *o = J->dst + (size_t)y * w * 4;
  for (int x = 0; x < w; x++, in += 4, o += 4) {
    float u = ((float)x - J->cx) * J->invR, u2 = u * u, uv2 = 2.f * u * v, r2 = u2 + v2;
    float p1x = 3.f * u2 + v2, p2y = u2 + 3.f * v2;
    float sxR = (float)x + pR[0] + pR[2] * u + pR[3] * u * r2 + pR[4] * p1x + pR[5] * uv2;
    float syR = (float)y + pR[1] + pR[2] * v + pR[3] * v * r2 + pR[4] * uv2 + pR[5] * p2y;
    float sxB = (float)x + pB[0] + pB[2] * u + pB[3] * u * r2 + pB[4] * p1x + pB[5] * uv2;
    float syB = (float)y + pB[1] + pB[2] * v + pB[3] * v * r2 + pB[4] * uv2 + pB[5] * p2y;
    o[0] = ca_bicubic(J->src, w, h, sxR, syR, 0);
    o[1] = in[1];
    o[2] = ca_bicubic(J->src, w, h, sxB, syB, 2);
    o[3] = in[3];
  }
}

int nr_ca_apply(const uint16_t *src, uint16_t *dst, int w, int h, const NRCA *ca) {
  if (!src || !dst || !ca || w < 16 || h < 16) return 0;
  uint16_t *tmp = NULL;
  if (src == dst) {
    tmp = (uint16_t *)malloc((size_t)w * h * 4 * sizeof(uint16_t));
    if (!tmp) return 0;
    memcpy(tmp, src, (size_t)w * h * 4 * sizeof(uint16_t));
    src = tmp;
  }
  CAApplyJob J;
  J.src = src; J.dst = dst; J.w = w; J.h = h;
  J.cx = 0.5f * (float)w; J.cy = 0.5f * (float)h;
  J.invR = 1.f / hypotf(J.cx, J.cy);
  memcpy(J.r, ca->r, sizeof(J.r));
  memcpy(J.b, ca->b, sizeof(J.b));
  nr_parallel(h, ca_apply_row, &J);
  free(tmp);
  return 1;
}

/* ============================================================================
 * 3. REBATE-ONLY 2D QUADRATIC FLAT-FIELD CALIBRATION (nr_flat_rebate)
 * ============================================================================ */
typedef struct { float u, v, rgb[3]; int frame; } FlatPatch;
struct NRFlatRoll {
  FlatPatch *p;
  int count, cap, frames;
};

NRFlatRoll *nr_flat_begin(void) {
  return (NRFlatRoll *)calloc(1, sizeof(NRFlatRoll));
}
void nr_flat_free(NRFlatRoll *acc) {
  if (!acc) return;
  free(acc->p); free(acc);
}

int nr_flat_add(NRFlatRoll *acc, const uint16_t *rgba, int w, int h) {
  if (!acc || !rgba || w < 128 || h < 128) return 0;
  int P = 24, step = 24;
  int my = (int)(h * 0.055f), mx = (int)(w * 0.055f);
  float cx = 0.5f * (float)w, cy = 0.5f * (float)h;
  FlatPatch *local = NULL; int lc = 0, lcap = 0;
  float maxG = 0.f;
  for (int y = 8; y + P < h - 8; y += step) {
    for (int x = 8; x + P < w - 8; x += step) {
      if (y > my && y + P < h - my && x > mx && x + P < w - mx) continue;
      double s[3] = {0}, sqG = 0;
      for (int j = 0; j < P; j += 2) {
        const uint16_t *row = rgba + ((size_t)(y + j) * w + x) * 4;
        for (int i = 0; i < P; i += 2) {
          float r = row[4 * i], g = row[4 * i + 1], b = row[4 * i + 2];
          s[0] += r; s[1] += g; s[2] += b; sqG += (double)g * g;
        }
      }
      float inv = 1.f / (float)((P / 2) * (P / 2));
      float m[3] = {(float)(s[0] * inv), (float)(s[1] * inv), (float)(s[2] * inv)};
      float varG = (float)(sqG * inv - (double)m[1] * m[1]);
      float cv = m[1] > 10.f ? sqrtf(varG > 0.f ? varG : 0.f) / m[1] : 9.f;
      if (m[0] < 50.f || m[1] < 50.f || m[2] < 50.f || cv > 0.055f) continue;
      if (m[1] > maxG) maxG = m[1];
      if (lc == lcap) {
        lcap = lcap ? lcap * 2 : 256;
        FlatPatch *np = (FlatPatch *)realloc(local, sizeof(FlatPatch) * (size_t)lcap);
        if (!np) { free(local); return 0; }
        local = np;
      }
      local[lc].u = ((float)x + 0.5f * P - cx) / cx;
      local[lc].v = ((float)y + 0.5f * P - cy) / cy;
      local[lc].rgb[0] = m[0]; local[lc].rgb[1] = m[1]; local[lc].rgb[2] = m[2];
      local[lc].frame = acc->frames;
      lc++;
    }
  }
  if (!lc || maxG < 100.f) { free(local); return 0; }
  float *rg = (float *)malloc(sizeof(float) * (size_t)lc * 2);
  if (!rg) { free(local); return 0; }
  float *bg = rg + lc; int k = 0;
  for (int i = 0; i < lc; i++) {
    if (local[i].rgb[1] < 0.65f * maxG) continue;
    rg[k] = logf(local[i].rgb[0] / local[i].rgb[1]);
    bg[k] = logf(local[i].rgb[2] / local[i].rgb[1]);
    k++;
  }
  if (k < 6) { free(rg); free(local); return 0; }
  float mRG = quantile_f(rg, k, 0.5f), mBG = quantile_f(bg, k, 0.5f);
  int added = 0;
  for (int i = 0; i < lc; i++) {
    if (local[i].rgb[1] < 0.65f * maxG) continue;
    float r_g = logf(local[i].rgb[0] / local[i].rgb[1]);
    float b_g = logf(local[i].rgb[2] / local[i].rgb[1]);
    if (fabsf(r_g - mRG) > 0.08f || fabsf(b_g - mBG) > 0.10f) continue;
    if (acc->count == acc->cap) {
      int ncap = acc->cap ? acc->cap * 2 : 512;
      FlatPatch *np = (FlatPatch *)realloc(acc->p, sizeof(FlatPatch) * (size_t)ncap);
      if (!np) { free(rg); free(local); return added; }
      acc->p = np;
      acc->cap = ncap;
    }
    acc->p[acc->count++] = local[i];
    added++;
  }
  free(rg); free(local);
  acc->frames++;
  return added;
}

int nr_flat_finish(NRFlatRoll *acc, NRFlat *out) {
  if (!acc || !out) return 0;
  memset(out, 0, sizeof(*out));
  if (acc->count < 24) return 0;
  /* Require clear-rebate patches on at least 2 distinct perimeter borders (rejects borderless scene gradients) */
  int border_cnt[4] = {0, 0, 0, 0};
  for (int i = 0; i < acc->count; i++) {
    if (acc->p[i].u < -0.70f) border_cnt[0]++;
    if (acc->p[i].u >  0.70f) border_cnt[1]++;
    if (acc->p[i].v < -0.70f) border_cnt[2]++;
    if (acc->p[i].v >  0.70f) border_cnt[3]++;
  }
  int active_borders = (border_cnt[0] >= 6) + (border_cnt[1] >= 6) + (border_cnt[2] >= 6) + (border_cnt[3] >= 6);
  if (active_borders < 2) return 0;
  int n = acc->count, nf = acc->frames > 0 ? acc->frames : 1;
  float *fmed = (float *)calloc((size_t)nf * 3, sizeof(float));
  float *tmp = (float *)malloc(sizeof(float) * (size_t)n);
  if (!fmed || !tmp) { free(fmed); free(tmp); return 0; }
  for (int f = 0; f < nf; f++) {
    for (int c = 0; c < 3; c++) {
      int k = 0;
      for (int i = 0; i < n; i++) if (acc->p[i].frame == f) tmp[k++] = acc->p[i].rgb[c];
      fmed[f * 3 + c] = k ? quantile_f(tmp, k, 0.5f) : 1.f;
    }
  }
  free(tmp);

  double rmseB = 0, rmseA = 0;
  for (int c = 0; c < 3; c++) {
    double th[6] = {0};
    for (int it = 0; it < 6; it++) {
      double A[8][8] = {{0}}, B[8] = {0};
      for (int i = 1; i < 6; i++) A[i][i] = 2e-3;
      A[0][0] = 1e-6;
      for (int i = 0; i < n; i++) {
        float med = fmed[acc->p[i].frame * 3 + c];
        if (med <= 1.f) continue;
        double y = log((double)acc->p[i].rgb[c] / (double)med);
        double u = acc->p[i].u, v = acc->p[i].v;
        double f[6] = {1.0, u, v, u * u, u * v, v * v};
        double pred = 0; for (int k = 0; k < 6; k++) pred += th[k] * f[k];
        double err = y - pred;
        double wgt = it == 0 ? 1.0 : 1.0 / (1.0 + (err / 0.08) * (err / 0.08));
        for (int a = 0; a < 6; a++) {
          B[a] += wgt * f[a] * y;
          for (int b = 0; b < 6; b++) A[a][b] += wgt * f[a] * f[b];
        }
      }
      double sol[8] = {0};
      if (solve_linear(6, A, B, sol)) for (int k = 0; k < 6; k++) th[k] = sol[k];
    }
    for (int k = 0; k < 5; k++) out->c[c][k] = (float)th[k + 1];
    if (c == 1) {
      double sb = 0, sa = 0;
      for (int i = 0; i < n; i++) {
        float med = fmed[acc->p[i].frame * 3 + 1];
        double y = log((double)acc->p[i].rgb[1] / (double)med);
        double u = acc->p[i].u, v = acc->p[i].v;
        double pred = th[0] + th[1] * u + th[2] * v + th[3] * u * u + th[4] * u * v + th[5] * v * v;
        sb += y * y; sa += (y - pred) * (y - pred);
      }
      rmseB = sqrt(sb / n); rmseA = sqrt(sa / n);
    }
  }
  free(fmed);
  out->patches = n;
  out->rmse_before = (float)rmseB;
  out->rmse_after = (float)rmseA;
  return 1;
}

int nr_flat_rebate(const uint16_t *rgba, int w, int h, NRFlat *out) {
  NRFlatRoll *acc = nr_flat_begin();
  if (!acc) return 0;
  int ok = nr_flat_add(acc, rgba, w, h) > 0 && nr_flat_finish(acc, out);
  nr_flat_free(acc);
  return ok;
}

typedef struct { uint16_t *rgba; int w, h; float cx, cy; const NRFlat *flat; } FlatApplyJob;
static void flat_apply_row(void *ctx, int y, int worker) {
  (void)worker;
  FlatApplyJob *J = (FlatApplyJob *)ctx;
  int w = J->w;
  float v = ((float)y - J->cy) / J->cy, v2 = v * v;
  uint16_t *o = J->rgba + (size_t)y * w * 4;
  for (int x = 0; x < w; x++, o += 4) {
    float u = ((float)x - J->cx) / J->cx, u2 = u * u, uv = u * v;
    for (int c = 0; c < 3; c++) {
      const float *k = J->flat->c[c];
      float lg = -(k[0] * u + k[1] * v + k[2] * u2 + k[3] * uv + k[4] * v2);
      float g = opt_cl(expf(lg), 0.75f, 1.35f);
      o[c] = (uint16_t)opt_icl((int)((float)o[c] * g + 0.5f), 0, 65535);
    }
  }
}

int nr_flat_apply(uint16_t *rgba, int w, int h, const NRFlat *flat) {
  if (!rgba || !flat || w < 16 || h < 16) return 0;
  FlatApplyJob J = {rgba, w, h, 0.5f * (float)w, 0.5f * (float)h, flat};
  nr_parallel(h, flat_apply_row, &J);
  return 1;
}

/* ============================================================================
 * 4. PHYSICS-GATED FILM DUST, HAIR, FIBRE & SCRATCH REPAIR (nr_dust v4)
 * ============================================================================ */
typedef struct {
  const uint16_t *src;
  uint16_t *D;
  int w, h;
} DustDensJob;

static void dust_dens_row(void *ctx, int y, int worker) {
  (void)worker;
  DustDensJob *J = (DustDensJob *)ctx;
  const uint16_t *s = J->src + (size_t)y * J->w * 4;
  uint16_t *d = J->D + (size_t)y * J->w * 3;
  for (int x = 0; x < J->w; x++) {
    for (int c = 0; c < 3; c++) {
      float v = (float)s[4 * x + c];
      if (v < 15.f) v = 15.f;
      int q = (int)(-log10f(v * (1.f / 65535.f)) * 10000.f + 0.5f);
      d[3 * x + c] = (uint16_t)opt_icl(q, 0, 65535);
    }
  }
}

typedef struct {
  const uint16_t *D;
  uint8_t *seed;
  float *peakD;
  int w, h, x0, x1, y0, y1, is_bw;
  float thr_min, thr_iso1;
} DustDetectJob;

static void dust_detect_row(void *ctx, int y, int worker) {
  (void)worker;
  DustDetectJob *J = (DustDetectJob *)ctx;
  if (y < J->y0 || y >= J->y1) return;
  const int w = J->w;
  const uint16_t *D = J->D;
  const uint16_t *dRow = D + (size_t)y * w * 3;
  static const int dirs[4][2] = {{1, 0}, {0, 1}, {1, 1}, {1, -1}};
  static const int rads[3] = {4, 7, 11};
  static const int rx[12] = {-14, 14, 0, 0, -10, 10, -10, 10, -14, 14, -5, 5};
  static const int ry[12] = {0, 0, -14, 14, -10, 10, 10, -10, -5, 5, -14, 14};
  const int quick_thr = (int)(J->thr_min * 8500.f);

  for (int x = J->x0; x < J->x1; x++) {
    int dg0 = dRow[3 * x + 1];
    int m1 = dRow[3 * (x - 8) + 1], m2 = dRow[3 * (x + 8) + 1];
    int m3 = D[((size_t)(y - 8) * w + x) * 3 + 1], m4 = D[((size_t)(y + 8) * w + x) * 3 + 1];
    int mn8 = m1 < m2 ? m1 : m2;
    if (m3 < mn8) mn8 = m3;
    if (m4 < mn8) mn8 = m4;
    if (dg0 - mn8 < quick_thr) continue;

    float bestDelta[3] = {0, 0, 0}, innerDelta = 0.f, bestSymG = 0.f;
    int axesIso = 0, symAxes = 0;
    int c_start = J->is_bw ? 1 : 0, c_end = J->is_bw ? 2 : 3;
    for (int c = c_start; c < c_end; c++) {
      float c0 = D[((size_t)y * w + x) * 3 + c] * 1e-4f;
      float bestD = 0.f, bestIn = 0.f, bestSym = 0.f;
      int iso = 0, sym = 0;
      for (int d = 0; d < 4; d++) {
        int dx = dirs[d][0], dy = dirs[d][1];
        float bestAxis = 0.f, axisSym = 0.f;
        for (int ri = 0; ri < 3; ri++) {
          int rad = rads[ri];
          float a = D[((size_t)(y - dy * rad) * w + (x - dx * rad)) * 3 + c] * 1e-4f;
          float b = D[((size_t)(y + dy * rad) * w + (x + dx * rad)) * 3 + c] * 1e-4f;
          float mx = a > b ? a : b, mn = a < b ? a : b;
          float delta = c0 - mx;
          float span = c0 - mn;
          float s = span > 1e-4f ? delta / span : 0.f;
          if (delta > bestAxis) { bestAxis = delta; axisSym = s; }
          if (c == 1 && rad == 4 && delta > bestIn) bestIn = delta;
        }
        if (bestAxis > 0.14f) iso++;
        float s_req = bestAxis >= 0.70f ? 0.42f : 0.58f;
        if (bestAxis > 0.14f && axisSym >= s_req) sym++;
        if (bestAxis > bestD) { bestD = bestAxis; bestSym = axisSym; }
      }
      bestDelta[c] = bestD;
      if (c == 1) { axesIso = iso; symAxes = sym; innerDelta = bestIn; bestSymG = bestSym; }
    }
    float dG = bestDelta[1], dMin = dG, dMax = dG;
    if (!J->is_bw) {
      float c0B = D[((size_t)y * w + x) * 3 + 2] * 1e-4f;
      float bgB = c0B - bestDelta[2];
      float rgMin = fminf(bestDelta[0], bestDelta[1]);
      float rgMax = fmaxf(bestDelta[0], bestDelta[1]);
      /* Near the 15-ADU blue read-noise floor (D >= 3.64): available blue headroom is compressed */
      float blueHeadroom = fmaxf(0.f, 3.64f - bgB);
      if (bgB > 2.2f || c0B > 3.1f) {
        if (rgMax / fmaxf(1e-4f, rgMin) > 1.28f) continue;
        float reqB = fminf(0.45f * rgMin, 0.50f * blueHeadroom);
        if (bestDelta[2] < reqB) continue;
        dMin = rgMin; dMax = rgMax;
      } else {
        dMin = fminf(rgMin, bestDelta[2]);
        dMax = fmaxf(rgMax, bestDelta[2]);
        if (dMax / fmaxf(1e-4f, dMin) > 1.28f) continue;
      }
    }
    if (dMin < J->thr_min) continue;
    if (axesIso < 2 && dMin < J->thr_iso1) continue;
    if (symAxes < 1 || (bestSymG < 0.58f && dG < 0.70f)) continue;
    if (innerDelta < 0.40f * dG) continue;

    float rVals[12], rMean = 0.f, maxOpp = 0.f;
    for (int k = 0; k < 12; k++) {
      rVals[k] = D[((size_t)(y + ry[k]) * w + (x + rx[k])) * 3 + 1] * 1e-4f;
      rMean += rVals[k];
    }
    for (int k = 0; k < 12; k += 2) {
      float opp = fabsf(rVals[k] - rVals[k + 1]);
      if (opp > maxOpp) maxOpp = opp;
    }
    rMean /= 12.f;
    float rVar = 0.f;
    for (int k = 0; k < 12; k++) rVar += (rVals[k] - rMean) * (rVals[k] - rMean);
    float rStd = sqrtf(rVar / 12.f);
    if (rStd > 0.11f || dG < 4.0f * rStd) continue;
    if (maxOpp > 0.16f && dG < 3.2f * maxOpp) continue;

    J->seed[(size_t)y * w + x] = 1;
    J->peakD[(size_t)y * w + x] = dG;
  }
}

#define DUST_PLAIN .032f
typedef struct { int y, x; } Pt;
typedef struct {
  int start, count, cy, cx, minY, maxY, minX, maxX;
  float pk;
} DustComp;

#define DUST_NEAR 100
static inline int dust_gap(int a0, int a1, int b0, int b1) { return a1 < b0 ? b0 - a1 : b1 < a0 ? a0 - b1 : 0; }
static int dust_beside(const DustComp *a, const DustComp *b) { return dust_gap(a->minX, a->maxX, b->minX, b->maxX) <= DUST_NEAR && dust_gap(a->minY, a->maxY, b->minY, b->maxY) <= DUST_NEAR; }
/* Pieces of one hair lie close together and count as one (group). Several separate marks side by side are a pattern (ledges, windows,
   railings, rows of lamps), not dust: a long mark may have one other near it, a speck three. pattern: 1 where there are more */
static void dust_patterns(const DustComp *comps, const int *group, uint8_t *pattern, int n) {
  for (int i = 0; i < n; i++) {
    int seen[4], others = 0, longest = 0;
    for (int j = 0; j < n; j++) if (group[j] == group[i]) {
      int d = (int)hypotf((float)(dust_gap(comps[i].minX, comps[i].maxX, comps[j].minX, comps[j].maxX) + comps[j].maxX - comps[j].minX), (float)(dust_gap(comps[i].minY, comps[i].maxY, comps[j].minY, comps[j].maxY) + comps[j].maxY - comps[j].minY));
      if (d > longest) longest = d;
    }
    int most = longest < 16 ? 3 : 1;
    for (int j = 0; j < n && others <= most; j++) {
      if (group[j] == group[i] || !dust_beside(&comps[i], &comps[j])) continue;
      int known = 0;
      for (int k = 0; k < others; k++) if (seen[k] == group[j]) known = 1;
      if (!known) seen[others++] = group[j];
    }
    pattern[i] = others > most;
  }
}
/* also the marks at the ends of a pattern, which have fewer beside them */
static int part_of_pattern(const DustComp *comps, const int *group, const uint8_t *pattern, int n, int i) {
  if (!pattern) return 0;
  for (int j = 0; j < n; j++) if (pattern[j] && (group[j] == group[i] || dust_beside(&comps[i], &comps[j]))) return 1;
  return 0;
}
/* Is the place around a suspected speck or hair plain (sky, wall, water)? Dust lies on the film, so it can fall anywhere, but window ledges,
   rails and clock hands are also thin, light and two-sided: among such detail nothing in the picture can tell the two apart, and a wrong
   repair erases something real. So only marks on a plain background are repaired. A smooth slope of light is allowed for.
   Returns how far the surroundings leave a smooth slope at 9 places in 10 (density), so that the faint ends of a hair do not count;
   9 if there is too little to judge. busy: the part of the surroundings that stands out about as much as the mark itself */
static float dust_unevenness(const uint16_t *D, const uint8_t *seed, int w, int h, const DustComp *cp, float *worst, float *busy) {
  enum { MOST = 1600, AROUND = 34, CLEAR = 7 };
  float X[MOST], Y[MOST], V[MOST]; int n = 0, seen = 0;
  int H = cp->maxY - cp->minY + 2 * AROUND, W = cp->maxX - cp->minX + 2 * AROUND, step = 5;
  while ((H / step + 1) * (W / step + 1) > MOST) step++;
  for (int y = cp->minY - AROUND; y <= cp->maxY + AROUND; y += step) for (int x = cp->minX - AROUND; x <= cp->maxX + AROUND; x += step) {
    if (y < CLEAR || x < CLEAR || y >= h - CLEAR || x >= w - CLEAR) continue;
    seen++; int hit = 0, sum = 0;
    for (int j = -CLEAR; j <= CLEAR && !hit; j++) for (int i = -CLEAR; i <= CLEAR; i++) if (seed[(size_t)(y + j) * w + x + i]) { hit = 1; break; }
    if (hit) continue;
    for (int j = -2; j <= 2; j++) for (int i = -2; i <= 2; i++) sum += D[((size_t)(y + j) * w + x + i) * 3 + 1];
    X[n] = (float)(x - cp->cx); Y[n] = (float)(y - cp->cy); V[n++] = (float)sum * (1e-4f / 25.f);
  }
  *worst = 9.f; *busy = 1.f; if (n < 24 || n * 2 < seen) return 9.f;
  double mx = 0, my = 0, mv = 0, xx = 0, xy = 0, yy = 0, xv = 0, yv = 0;
  for (int i = 0; i < n; i++) { mx += X[i]; my += Y[i]; mv += V[i]; } mx /= n; my /= n; mv /= n;
  for (int i = 0; i < n; i++) { double a = X[i] - mx, b = Y[i] - my, v = V[i] - mv; xx += a * a; xy += a * b; yy += b * b; xv += a * v; yv += b * v; }
  double det = xx * yy - xy * xy, kx = 0, ky = 0, top = 0; if (det > 1e-3) { kx = (xv * yy - yv * xy) / det; ky = (yv * xx - xv * xy) / det; }
  for (int i = 0; i < n; i++) { double r = fabs(V[i] - mv - kx * (X[i] - mx) - ky * (Y[i] - my)); if (r > top) top = r; X[i] = (float)r; }
  int like = 0; for (int i = 0; i < n; i++) like += X[i] > .35f * cp->pk;
  *busy = (float)like / (float)n; *worst = (float)top; return quantile_f(X, n, .9f);
}

static float xorshift_randn(uint32_t *rng) {
  float s = 0.f;
  for (int k = 0; k < 4; k++) {
    *rng = (*rng) * 1664525u + 1013904223u;
    s += (float)((*rng) >> 16) * (1.f / 65536.f);
  }
  return (s - 2.f) * 1.7320508f;
}

int nr_dust_repair(const uint16_t *src, uint16_t *dst, int w, int h,
                   float strength, int is_bw, uint8_t *mask_out, NRDustStats *stats) {
  if (!src || !dst || w < 64 || h < 64) return 0;
  if (stats) memset(stats, 0, sizeof(*stats));
  if (src != dst) memcpy(dst, src, (size_t)w * h * 4 * sizeof(uint16_t));
  if (mask_out) memset(mask_out, 0, (size_t)w * h);
  strength = opt_cl(strength, 0.f, 1.f);
  if (strength <= 0.001f) return 1;

  size_t npix = (size_t)w * h;
  uint16_t *D = (uint16_t *)malloc(npix * 3 * sizeof(uint16_t));
  uint8_t *seed = (uint8_t *)calloc(npix, 1);
  uint8_t *vis = (uint8_t *)calloc(npix, 1);
  uint8_t *mask = mask_out ? mask_out : (uint8_t *)calloc(npix, 1);
  float *peakD = (float *)calloc(npix, sizeof(float));
  if (!D || !seed || !vis || !mask || !peakD) {
    free(D); free(seed); free(vis); if (!mask_out) free(mask); free(peakD);
    return 0;
  }

  DustDensJob dj = {src, D, w, h};
  nr_parallel(h, dust_dens_row, &dj);

  int y0 = (int)(h * 0.085f), y1 = (int)(h * 0.915f);
  int x0 = (int)(w * 0.085f), x1 = (int)(w * 0.915f);
  if (y0 < 16) y0 = 16;
  if (y1 > h - 16) y1 = h - 16;
  if (x0 < 16) x0 = 16;
  if (x1 > w - 16) x1 = w - 16;

  DustDetectJob det = {D, seed, peakD, w, h, x0, x1, y0, y1, is_bw,
                       0.28f - 0.10f * strength, 0.36f - 0.08f * strength};
  nr_parallel(h, dust_detect_row, &det);

  int qcap = 4096, pt_cap = 4096, pt_n = 0, comp_cap = 256, comp_n = 0;
  Pt *queue = (Pt *)malloc(sizeof(Pt) * (size_t)qcap);
  Pt *all_pts = (Pt *)malloc(sizeof(Pt) * (size_t)pt_cap);
  DustComp *comps = (DustComp *)malloc(sizeof(DustComp) * (size_t)comp_cap);
  if (!queue || !all_pts || !comps) {
    free(queue); free(all_pts); free(comps);
    free(D); free(seed); free(vis); if (!mask_out) free(mask); free(peakD);
    return 0;
  }

  for (int y = y0; y < y1; y++) {
    for (int x = x0; x < x1; x++) {
      size_t idx = (size_t)y * w + x;
      if (!seed[idx] || vis[idx]) continue;
      int qh = 0, qt = 0, p_start = pt_n;
      int minX = x, maxX = x, minY = y, maxY = y;
      float pk = 0.f;
      queue[qt++] = (Pt){y, x}; vis[idx] = 1;
      while (qh < qt) {
        Pt cur = queue[qh++];
        if (pt_n == pt_cap) {
          int ncap = pt_cap <= INT_MAX / 2 ? pt_cap * 2 : 0;
          Pt *np = ncap ? (Pt *)realloc(all_pts, sizeof(Pt) * (size_t)ncap) : NULL;
          if (!np) {
            free(queue); free(all_pts); free(comps); free(D); free(seed); free(vis);
            if (!mask_out) free(mask);
            free(peakD);
            return 0;
          }
          all_pts = np;
          pt_cap = ncap;
        }
        all_pts[pt_n++] = cur;
        if (cur.x < minX) minX = cur.x;
        if (cur.x > maxX) maxX = cur.x;
        if (cur.y < minY) minY = cur.y;
        if (cur.y > maxY) maxY = cur.y;
        float pd = peakD[(size_t)cur.y * w + cur.x];
        if (pd > pk) pk = pd;
        for (int dy = -3; dy <= 3; dy++) for (int dx = -3; dx <= 3; dx++) {
          int ny = cur.y + dy, nx = cur.x + dx;
          if (ny < y0 || ny >= y1 || nx < x0 || nx >= x1) continue;
          size_t ni = (size_t)ny * w + nx;
          if (seed[ni] && !vis[ni]) {
            if (qt == qcap) {
              int ncap = qcap * 2;
              Pt *nq = (Pt *)realloc(queue, sizeof(Pt) * (size_t)ncap);
              if (!nq) continue;
              queue = nq;
              qcap = ncap;
            }
            vis[ni] = 1; queue[qt++] = (Pt){ny, nx};
          }
        }
      }
      int area = pt_n - p_start, bw = maxX - minX + 1, bh = maxY - minY + 1;
      float diag = hypotf((float)bw, (float)bh), thick = (float)area / fmaxf(1.f, diag);
      if (area < 2 || (area > 220 && thick > 6.f)) { pt_n = p_start; continue; }
      if (comp_n == comp_cap) {
        int ncap = comp_cap * 2;
        DustComp *nc = (DustComp *)realloc(comps, sizeof(DustComp) * (size_t)ncap);
        if (!nc) { pt_n = p_start; break; }
        comps = nc;
        comp_cap = ncap;
      }
      comps[comp_n++] = (DustComp){p_start, area, (minY + maxY) / 2, (minX + maxX) / 2, minY, maxY, minX, maxX, pk};
    }
  }

  int bg_cap = 2048;
  float *bg[3] = {
    (float *)malloc(sizeof(float) * (size_t)bg_cap),
    (float *)malloc(sizeof(float) * (size_t)bg_cap),
    (float *)malloc(sizeof(float) * (size_t)bg_cap)
  };
  Pt *grown = (Pt *)malloc(sizeof(Pt) * 2048);
  int rejected_edges = 0, speck_cnt = 0, hair_cnt = 0;

  int *group = (int *)malloc(sizeof(int) * (size_t)(comp_n > 0 ? comp_n : 1));
  uint8_t *pattern = (uint8_t *)calloc((size_t)(comp_n > 0 ? comp_n : 1), 1);
  if (group) {
    for (int i = 0; i < comp_n; i++) group[i] = i;
    for (int i = 0; i < comp_n; i++) for (int j = i + 1; j < comp_n; j++) {
      if (group[i] == group[j] || dust_gap(comps[i].minX, comps[i].maxX, comps[j].minX, comps[j].maxX) > 14 || dust_gap(comps[i].minY, comps[i].maxY, comps[j].minY, comps[j].maxY) > 14) continue;
      int from = group[j], to = group[i];
      for (int k = 0; k < comp_n; k++) if (group[k] == from) group[k] = to;
    }
    if (pattern) dust_patterns(comps, group, pattern, comp_n);
  }

  if (bg[0] && bg[1] && bg[2] && grown) {
    for (int i = 0; i < comp_n; i++) {
      int nbrs = 0;
      for (int j = 0; j < comp_n; j++) {
        if (i != j && abs(comps[i].cy - comps[j].cy) < 70 && abs(comps[i].cx - comps[j].cx) < 70) nbrs++;
      }
      if (nbrs >= 4 && comps[i].pk < 0.55f) continue;
      DustComp *cp = &comps[i];

      if (group && part_of_pattern(comps, group, pattern, comp_n, i)) { rejected_edges++; continue; }
      float worst, busy, uneven = dust_unevenness(D, seed, w, h, cp, &worst, &busy);
#ifdef DUST_TRACE
      fprintf(stderr, "comp %d %d pk %.2f n %d uneven %.4f worst %.3f busy %.3f\n", cp->cx, cp->cy, cp->pk, cp->count, uneven, worst, busy);
#endif
      if (uneven > DUST_PLAIN || busy > .04f || worst > .8f * cp->pk || cp->pk < 8.f * uneven) { rejected_edges++; continue; }

      int by0 = opt_icl(cp->minY - 18, 1, h - 2), by1 = opt_icl(cp->maxY + 18, 1, h - 2);
      int bx0 = opt_icl(cp->minX - 18, 1, w - 2), bx1 = opt_icl(cp->maxX + 18, 1, w - 2);
      int bn = 0;
      double sTop = 0, sBot = 0, sLft = 0, sRgt = 0;
      int nTop = 0, nBot = 0, nLft = 0, nRgt = 0;
      for (int y = by0; y <= by1; y += 2) {
        for (int x = bx0; x <= bx1; x += 2) {
          if (y >= cp->minY - 4 && y <= cp->maxY + 4 && x >= cp->minX - 4 && x <= cp->maxX + 4) continue;
          if (bn == bg_cap) {
            int ncap = bg_cap * 2;
            float *nb0 = (float *)realloc(bg[0], sizeof(float) * (size_t)ncap);
            if (!nb0) break;
            bg[0] = nb0;
            float *nb1 = (float *)realloc(bg[1], sizeof(float) * (size_t)ncap);
            if (!nb1) break;
            bg[1] = nb1;
            float *nb2 = (float *)realloc(bg[2], sizeof(float) * (size_t)ncap);
            if (!nb2) break;
            bg[2] = nb2;
            bg_cap = ncap;
          }
          size_t bi = (size_t)y * w + x;
          float dr = D[bi * 3] * 1e-4f, dg = D[bi * 3 + 1] * 1e-4f, db = D[bi * 3 + 2] * 1e-4f;
          bg[0][bn] = dr; bg[1][bn] = dg; bg[2][bn] = db; bn++;
          if (y < cp->minY - 4 && x >= cp->minX && x <= cp->maxX) { sTop += dg; nTop++; }
          if (y > cp->maxY + 4 && x >= cp->minX && x <= cp->maxX) { sBot += dg; nBot++; }
          if (x < cp->minX - 4 && y >= cp->minY && y <= cp->maxY) { sLft += dg; nLft++; }
          if (x > cp->maxX + 4 && y >= cp->minY && y <= cp->maxY) { sRgt += dg; nRgt++; }
        }
      }
      if (bn < 8) continue;
      double diffV = (nTop > 2 && nBot > 2) ? fabs(sTop / nTop - sBot / nBot) : 0.0;
      double diffH = (nLft > 2 && nRgt > 2) ? fabs(sLft / nLft - sRgt / nRgt) : 0.0;
      double maxSideDiff = diffV > diffH ? diffV : diffH;
      if (maxSideDiff > 0.14 && cp->pk < 0.62f) { rejected_edges++; continue; }

      float bgP75[3] = {
        quantile_f(bg[0], bn, 0.75f),
        quantile_f(bg[1], bn, 0.75f),
        quantile_f(bg[2], bn, 0.75f)
      };

      int gx0 = opt_icl(cp->minX - 30, 2, w - 3), gx1 = opt_icl(cp->maxX + 30, 2, w - 3);
      int gy0 = opt_icl(cp->minY - 30, 2, h - 3), gy1 = opt_icl(cp->maxY + 30, 2, h - 3);
      int qh = 0, qt = 0, gn = 0, leaked = 0;
      for (int k = 0; k < cp->count; k++) {
        Pt pt = all_pts[cp->start + k];
        size_t pi = (size_t)pt.y * w + pt.x;
        if (!mask[pi]) { mask[pi] = 2; queue[qt++] = pt; }
      }
      int gMinX = cp->minX, gMaxX = cp->maxX, gMinY = cp->minY, gMaxY = cp->maxY;
      static const int dy4[4] = {-1, 1, 0, 0}, dx4[4] = {0, 0, -1, 1};
      while (qh < qt) {
        Pt cur = queue[qh++];
        if (gn >= 1600) { leaked = 1; break; }
        grown[gn++] = cur;
        if (cur.x < gMinX) gMinX = cur.x;
        if (cur.x > gMaxX) gMaxX = cur.x;
        if (cur.y < gMinY) gMinY = cur.y;
        if (cur.y > gMaxY) gMaxY = cur.y;
        for (int k = 0; k < 4; k++) {
          int ny = cur.y + dy4[k], nx = cur.x + dx4[k];
          if (ny < gy0 || ny > gy1 || nx < gx0 || nx > gx1) continue;
          size_t ni = (size_t)ny * w + nx;
          if (mask[ni]) continue;
          float dr = D[ni * 3] * 1e-4f, dg = D[ni * 3 + 1] * 1e-4f, db = D[ni * 3 + 2] * 1e-4f;
          int ok = dg > bgP75[1] + 0.065f;
          if (ok && !is_bw) {
            int blue_ok = (bgP75[2] > 2.2f) ? (db >= bgP75[2] + fminf(0.042f, 0.35f * fmaxf(0.f, 3.64f - bgP75[2])))
                                            : (db > bgP75[2] + 0.042f);
            ok = (dr > bgP75[0] + 0.042f) && blue_ok;
          }
          if (ok) {
            if (qt == qcap) {
              int ncap = qcap * 2;
              Pt *nq = (Pt *)realloc(queue, sizeof(Pt) * (size_t)ncap);
              if (!nq) continue;
              queue = nq;
              qcap = ncap;
            }
            mask[ni] = 2; queue[qt++] = (Pt){ny, nx};
          }
        }
      }
      if (leaked) {
        for (int k = 0; k < gn; k++) mask[(size_t)grown[k].y * w + grown[k].x] = 0;
        for (int k = qh - 1; k < qt; k++) mask[(size_t)queue[k].y * w + queue[k].x] = 0;
        gn = cp->count < 2048 ? cp->count : 2048;
        memcpy(grown, all_pts + cp->start, sizeof(Pt) * (size_t)gn);
      }
      int r_dil = leaked ? 1 : 2;
      for (int k = 0; k < gn; k++) {
        for (int dy = -r_dil; dy <= r_dil; dy++) for (int dx = -r_dil; dx <= r_dil; dx++) {
          int ny = grown[k].y + dy, nx = grown[k].x + dx;
          if (ny >= 1 && ny < h - 1 && nx >= 1 && nx < w - 1) mask[(size_t)ny * w + nx] = 1;
        }
      }
      int bw = gMaxX - gMinX + 1, bh = gMaxY - gMinY + 1;
      float diag = hypotf((float)bw, (float)bh);
      if (diag >= 16.f && (float)gn / fmaxf(1.f, diag) < 10.f) hair_cnt++; else speck_cnt++;
    }
  }
  free(bg[0]); free(bg[1]); free(bg[2]); free(grown); free(group); free(pattern);
  free(all_pts); free(comps);

  int mask_pixels = 0;
  for (size_t i = 0; i < npix; i++) if (mask[i]) { mask[i] = 1; mask_pixels++; }

  memset(vis, 0, npix);
  uint32_t rng = 0x9E3779B9u;
  float blend = strength >= 0.5f ? 1.f : strength * 2.f;
  int comp_pt_cap = 4096;
  Pt *cpts = (Pt *)malloc(sizeof(Pt) * (size_t)comp_pt_cap);
  if (cpts) {
    static const int dy4[4] = {-1, 1, 0, 0}, dx4[4] = {0, 0, -1, 1};
    for (int y = y0; y < y1; y++) {
      for (int x = x0; x < x1; x++) {
        size_t idx = (size_t)y * w + x;
        if (!mask[idx] || vis[idx]) continue;
        int qh = 0, qt = 0, cn = 0;
        int minX = x, maxX = x, minY = y, maxY = y;
        queue[qt++] = (Pt){y, x}; vis[idx] = 1;
        while (qh < qt) {
          Pt cur = queue[qh++];
          if (cn == comp_pt_cap) {
            int ncap = comp_pt_cap * 2;
            Pt *nc = (Pt *)realloc(cpts, sizeof(Pt) * (size_t)ncap);
            if (!nc) break;
            cpts = nc;
            comp_pt_cap = ncap;
          }
          cpts[cn++] = cur;
          if (cur.x < minX) minX = cur.x;
          if (cur.x > maxX) maxX = cur.x;
          if (cur.y < minY) minY = cur.y;
          if (cur.y > maxY) maxY = cur.y;
          for (int k = 0; k < 4; k++) {
            int ny = cur.y + dy4[k], nx = cur.x + dx4[k];
            if (ny < 1 || ny >= h - 1 || nx < 1 || nx >= w - 1) continue;
            size_t ni = (size_t)ny * w + nx;
            if (mask[ni] && !vis[ni]) {
              if (qt == qcap) {
                int ncap = qcap * 2;
                Pt *nq = (Pt *)realloc(queue, sizeof(Pt) * (size_t)ncap);
                if (!nq) continue;
                queue = nq;
                qcap = ncap;
              }
              vis[ni] = 1; queue[qt++] = (Pt){ny, nx};
            }
          }
        }
        uint16_t *orig_rgb = NULL;
        if (blend < 1.f && cn > 0) {
          orig_rgb = (uint16_t *)malloc((size_t)cn * 3 * sizeof(uint16_t));
          if (orig_rgb) {
            for (int k = 0; k < cn; k++) {
              size_t ci = ((size_t)cpts[k].y * w + cpts[k].x) * 4;
              orig_rgb[k * 3 + 0] = src[ci + 0];
              orig_rgb[k * 3 + 1] = src[ci + 1];
              orig_rgb[k * 3 + 2] = src[ci + 2];
            }
          }
        }
        double bSum[3] = {0}, bSq[3] = {0}; int bCnt = 0;
        int ry0 = opt_icl(minY - 4, 1, h - 2), ry1 = opt_icl(maxY + 4, 1, h - 2);
        int rx0 = opt_icl(minX - 4, 1, w - 2), rx1 = opt_icl(maxX + 4, 1, w - 2);
        for (int by = ry0; by <= ry1; by++) {
          for (int bx = rx0; bx <= rx1; bx++) {
            if (mask[(size_t)by * w + bx]) continue;
            for (int c = 0; c < 3; c++) {
              float v = (float)dst[((size_t)by * w + bx) * 4 + c];
              bSum[c] += v; bSq[c] += (double)v * v;
            }
            bCnt++;
          }
        }
        float bMean[3] = {1000.f, 1000.f, 1000.f}, bStd[3] = {0, 0, 0};
        for (int c = 0; c < 3; c++) {
          if (bCnt > 0) bMean[c] = (float)(bSum[c] / bCnt);
          float var = bCnt > 1 ? (float)(bSq[c] / bCnt - (double)bMean[c] * bMean[c]) : 0.f;
          float sd = sqrtf(var > 0.f ? var : 0.f) * 0.65f;
          float cap = bMean[c] * 0.055f;
          bStd[c] = sd < cap ? sd : cap;
        }
        for (int k = 0; k < cn; k++) {
          size_t ci = ((size_t)cpts[k].y * w + cpts[k].x) * 4;
          for (int c = 0; c < 3; c++) dst[ci + c] = (uint16_t)opt_icl((int)(bMean[c] + 0.5f), 0, 65535);
        }
        int iters = cn > 150 ? 96 : 36;
        for (int it = 0; it < iters; it++) {
          for (int k = 0; k < cn; k++) {
            int py = cpts[k].y, px = cpts[k].x;
            size_t ci = ((size_t)py * w + px) * 4;
            size_t u = ((size_t)(py - 1) * w + px) * 4, d = ((size_t)(py + 1) * w + px) * 4;
            size_t l = ((size_t)py * w + px - 1) * 4, r = ((size_t)py * w + px + 1) * 4;
            for (int c = 0; c < 3; c++)
              dst[ci + c] = (uint16_t)(((int)dst[u + c] + dst[d + c] + dst[l + c] + dst[r + c] + 2) >> 2);
          }
        }
        for (int k = 0; k < cn; k++) {
          float gS = xorshift_randn(&rng);
          size_t ci = ((size_t)cpts[k].y * w + cpts[k].x) * 4;
          for (int c = 0; c < 3; c++) {
            float rep = (float)dst[ci + c] + (0.72f * gS + 0.28f * xorshift_randn(&rng)) * bStd[c];
            if (blend < 1.f) {
              float ov = orig_rgb ? (float)orig_rgb[k * 3 + c] : (float)src[ci + c];
              rep = (1.f - blend) * ov + blend * rep;
            }
            dst[ci + c] = (uint16_t)opt_icl((int)(rep + 0.5f), 0, 65535);
          }
        }
        free(orig_rgb);
      }
    }
    free(cpts);
  }
  free(queue); free(D); free(seed); free(vis); if (!mask_out) free(mask); free(peakD);
  if (stats) {
    stats->mask_pixels = mask_pixels;
    stats->speck_count = speck_cnt;
    stats->hair_count = hair_cnt;
    stats->rejected_edges = rejected_edges;
  }
  return 1;
}

void nr_clean(uint16_t *rgba, int w, int h, int is_bw, int *lens, int *dust) {
  static pthread_mutex_t one = PTHREAD_MUTEX_INITIALIZER;
  pthread_mutex_lock(&one);
  NRCA ca; NRDustStats st = {0};
  int ok = nr_ca_fit(rgba, w, h, &ca) && nr_ca_apply(rgba, rgba, w, h, &ca);
  if (!is_bw) nr_chroma_guided(rgba, w, h);
  int done = nr_dust_repair(rgba, rgba, w, h, .7f, is_bw, NULL, &st);
  pthread_mutex_unlock(&one);
  if (lens) *lens = ok;
  if (dust) *dust = done ? st.speck_count + st.hair_count : 0;
}

/* ============================================================================
 * 5. GRAIN-AWARE RADIALLY-ADAPTIVE SCAN DETAIL + HALOGUARD (CPU/Metal Parity)
 * Uses xfilm.c phase-separated 6-column SIMD inner loop (4.5x faster on CPU)
 * with exact 3x3 HaloGuard rolling rows for CPU <-> Metal parity.
 * ============================================================================ */
#define XFA_BH 48
#define XFA_E 3
#define XFA_STEP 256
#define XFA_TOP(mix) ((mix) <= .7f ? (mix) * 1.42f : .994f + .02f * ((mix) - .7f))

typedef struct {
  const uint16_t *raw;
  int pitch, w, h, n, halo_guard;
  float black[6][6], gain[12][12], mix, green;
  float W[2][36][3][49];
  uint16_t *out;
  int hot, *at;
  uint16_t *v;
  atomic_int bad;
  float *buf[16];
} XFAJob;

static inline void xfa_seven(float *restrict o, const float *const v[7], const float *w, int n) {
  const float a = w[0], b = w[1], c = w[2], d = w[3], e = w[4], f = w[5], g = w[6];
  const float *restrict A = v[0], *restrict B = v[1], *restrict C = v[2], *restrict D = v[3],
              *restrict F = v[4], *restrict G = v[5], *restrict H = v[6];
  for (int i = 0; i < n; i++)
    o[i] += a * A[i] + b * B[i] + c * C[i] + d * D[i] + e * F[i] + f * G[i] + g * H[i];
}

static void xfa_block(void *ctx, int blk, int worker) {
  XFAJob *J = (XFAJob *)ctx;
  const int w = J->w, h = J->h, n = J->n;
  const int y0 = blk * XFA_BH, y1 = y0 + XFA_BH < h ? y0 + XFA_BH : h;
  const int pad = J->halo_guard ? 1 : 0;
  const int rows_a = (y1 - y0) + 2 * pad;
  const int raw_rows = rows_a + 2 * XFA_E;
  size_t need_raw = (size_t)n * (size_t)raw_rows * 6;
  size_t need_a = (size_t)w * (size_t)rows_a * 3;
  size_t need_b = (size_t)w * (size_t)(y1 - y0) * 3;
  size_t need_t = (size_t)n * 6;
  float *mem = J->buf[worker & 15];
  if (!mem) {
    size_t max_raw = (size_t)n * (XFA_BH + 2 + 2 * XFA_E) * 6;
    size_t max_a = (size_t)w * (XFA_BH + 2) * 3;
    size_t max_b = (size_t)w * XFA_BH * 3;
    mem = (float *)malloc(sizeof(float) * (max_raw + max_a + max_b + need_t));
    if (!mem) { J->bad = 1; return; }
    J->buf[worker & 15] = mem;
  }
  float *rawB = mem;
  float *aBuf = rawB + need_raw;
  float *bBuf = aBuf + need_a;
  float *T = bBuf + need_b;

#define XFA_ROW(yy, p) (rawB + (size_t)n * (size_t)(((yy) - (y0 - pad) + XFA_E) * 6 + (p)))
  for (int y = y0 - pad - XFA_E; y < y1 + pad + XFA_E; y++) {
    int Y = opt_within6(y, h);
    const uint16_t *r = J->raw + (size_t)Y * J->pitch;
    int full = w / 6;
    for (int p = 0; p < 6; p++) {
      float *restrict o = XFA_ROW(y, p);
      float bl = J->black[Y % 6][p];
      float g0 = J->gain[Y % 12][p], g1 = J->gain[Y % 12][p + 6];
      for (int i = 0; i + 1 < full; i += 2) {
        o[i + 1] = ((float)r[6 * i + p] - bl) * g0;
        o[i + 2] = ((float)r[6 * i + 6 + p] - bl) * g1;
      }
      for (int i = full & ~1; i < n - 1; i++) {
        int c = opt_within6(6 * i + p, w);
        o[i + 1] = ((float)r[c] - bl) * J->gain[Y % 12][c % 12];
      }
      int c0 = opt_within6(p - 6, w);
      o[0] = ((float)r[c0] - bl) * J->gain[Y % 12][c0 % 12];
    }
    if (J->hot) {
      int a = 0, z = J->hot;
      while (a < z) { int m = (a + z) / 2; if (J->at[m] < Y * w) a = m + 1; else z = m; }
      for (; a < J->hot && J->at[a] < (Y + 1) * w; a++) {
        int c = J->at[a] - Y * w, p = c % 6;
        XFA_ROW(y, p)[c / 6 + 1] = ((float)J->v[a] - J->black[Y % 6][p]) * J->gain[Y % 12][c % 12];
      }
    }
  }

  for (int ri = 0; ri < rows_a; ri++) {
    int y = y0 - pad + ri;
    if (y < 0 || y >= h) continue;
    int want_b = (y >= y0 && y < y1);
    float *ao = aBuf + (size_t)ri * w * 3;
    float *bo = want_b ? (bBuf + (size_t)(y - y0) * w * 3) : NULL;
    for (int p = 0; p < 6; p++) {
      int q = (y % 6) * 6 + p;
      int m = (w - p + 5) / 6;
      memset(T, 0, sizeof(float) * (size_t)n * (want_b ? 6 : 3));
      for (int i0 = 0; i0 < m; i0 += XFA_STEP) {
        int l = m - i0 < XFA_STEP ? m - i0 : XFA_STEP;
        for (int dy = -XFA_E; dy <= XFA_E; dy++) {
          const float *v[7];
          for (int d = 0; d < 7; d++) {
            int s = p + d - XFA_E + 6;
            v[d] = XFA_ROW(y + dy, s % 6) + s / 6 + i0;
          }
          int c0 = (dy == -XFA_E || dy == XFA_E) ? 3 : 0;
          int c1 = want_b ? 6 : 3;
          for (int c = c0; c < c1; c++)
            xfa_seven(T + (size_t)c * n + i0, v, J->W[c / 3][q][c % 3] + (dy + XFA_E) * 7, l);
        }
      }
      for (int c = 0; c < 3; c++) {
        const float *restrict P = T + (size_t)c * n;
        for (int i = 0; i < m; i++) ao[(6 * i + p) * 3 + c] = P[i];
      }
      if (bo) {
        for (int c = 0; c < 3; c++) {
          const float *restrict S = T + (size_t)(c + 3) * n;
          for (int i = 0; i < m; i++) bo[(6 * i + p) * 3 + c] = S[i];
        }
      }
    }
  }
#undef XFA_ROW

  if (pad) {
    if (y0 - pad < 0) memcpy(aBuf, aBuf + (size_t)w * 3, sizeof(float) * (size_t)w * 3);
    if (y0 - pad + rows_a - 1 >= h)
      memcpy(aBuf + (size_t)(rows_a - 1) * w * 3, aBuf + (size_t)(rows_a - 2) * w * 3, sizeof(float) * (size_t)w * 3);
  }

  const float cx = 0.5f * (float)w, cy = 0.5f * (float)h;
  const float invCx = 1.f / cx, invCy = 1.f / cy;
  const float slope = 4.f * J->green;
  const float floor_ = 300.f * J->green * J->green;
  const float invBright = 1.f / (1100.f * J->green);
  const float haloNoise = 120.f * J->green;

  for (int y = y0; y < y1; y++) {
    float dy = ((float)y - cy) * invCy, dy2 = dy * dy;
    const float *aRow = aBuf + (size_t)(y - y0 + pad) * w * 3;
    const float *aUp = J->halo_guard ? aBuf + (size_t)(y - y0 + pad - 1) * w * 3 : aRow;
    const float *aDn = J->halo_guard ? aBuf + (size_t)(y - y0 + pad + 1) * w * 3 : aRow;
    const float *bRow = bBuf + (size_t)(y - y0) * w * 3;
    uint16_t *o = J->out + (size_t)y * w * 4;
    for (int x = 0; x < w; x++, o += 4) {
      float mix = J->mix;
      if (J->halo_guard && mix > 0.f) {
        float dx = ((float)x - cx) * invCx;
        float r2 = fminf(0.5f * (dx * dx + dy2), 1.f);
        mix = fminf(1.f, mix * (1.00f + 0.35f * r2));
      }
      float top = XFA_TOP(mix);
      float ag = aRow[3 * x + 1] > 0.f ? aRow[3 * x + 1] : 0.f;
      float d = bRow[3 * x + 1] - aRow[3 * x + 1];
      float l = ag * invBright;
      float low = mix * (0.2f + 0.5f * (l > 1.f ? 1.f : l));
      float much = low + (top - low) * (d * d) / (d * d + slope * ag + floor_);
      int xl = x > 0 ? x - 1 : 0, xr = x + 1 < w ? x + 1 : w - 1;
      for (int c = 0; c < 3; c++) {
        float u = aRow[3 * x + c] > 0.f ? aRow[3 * x + c] : 0.f;
        float f = u + much * (bRow[3 * x + c] - u);
        float lo = 0.4f * u, hi = 2.5f * u;
        if (J->halo_guard) {
          float n0 = fmaxf(aUp[3 * xl + c], 0.f), n1 = fmaxf(aUp[3 * x + c], 0.f), n2 = fmaxf(aUp[3 * xr + c], 0.f);
          float n3 = fmaxf(aRow[3 * xl + c], 0.f), n4 = u, n5 = fmaxf(aRow[3 * xr + c], 0.f);
          float n6 = fmaxf(aDn[3 * xl + c], 0.f), n7 = fmaxf(aDn[3 * x + c], 0.f), n8 = fmaxf(aDn[3 * xr + c], 0.f);
          float lo3 = fminf(fminf(fminf(n0, n1), fminf(n2, n3)), fminf(fminf(n4, n5), fminf(fminf(n6, n7), n8)));
          float hi3 = fmaxf(fmaxf(fmaxf(n0, n1), fmaxf(n2, n3)), fmaxf(fmaxf(n4, n5), fmaxf(fmaxf(n6, n7), n8)));
          float margin = 0.18f * (hi3 - lo3) + haloNoise;
          lo = fmaxf(lo, lo3 - margin);
          hi = fminf(hi, hi3 + margin);
        }
        // A hard neighbourhood clamp biases the mean of high-contrast grain.
        // Keep one eighth of the bounded residual, matching the Metal path.
        float bounded = opt_cl(f, 0.4f * u, 2.5f * u);
        float guarded = opt_cl(bounded, lo, hi);
        f = guarded + 0.125f * (bounded - guarded);
        if (f > 65535.f) f = 65535.f;
        o[c] = (uint16_t)(int)(f + 0.5f);
      }
      o[3] = 0;
    }
  }
}

int nr_xfilm_adaptive(const NRSensor *s, float detail, int halo_guard, uint16_t *out) {
  if (!valid_xtrans(s) || !out) return 0;
  XFAJob *J = (XFAJob *)calloc(1, sizeof(*J));
  if (!J) return 0;
  atomic_init(&J->bad, 0);
  float *flatW = (float *)malloc(sizeof(float) * 10584);
  float flatG[144];
  if (!flatW || !nr_xfilm_setup(s, flatW, flatG)) {
    free(flatW); free(J); return 0;
  }
  /* Transpose [2][36][49][3] -> [2][36][3][49] for phase-separated SIMD seven() */
  const float *p = flatW;
  for (int k = 0; k < 2; k++)
    for (int q = 0; q < 36; q++)
      for (int t = 0; t < 49; t++)
        for (int c = 0; c < 3; c++)
          J->W[k][q][c][t] = *p++;
  free(flatW);
  for (int i = 0; i < 144; i++) J->gain[i / 12][i % 12] = flatG[i];
  for (int i = 0; i < 36; i++) J->black[i / 6][i % 6] = (float)s->black[i / 6][i % 6];
  J->raw = s->raw; J->pitch = s->pitch; J->w = s->w; J->h = s->h; J->n = s->w / 6 + 4;
  J->mix = opt_cl(detail, 0.f, 1.f); J->green = s->mul[1];
  J->halo_guard = halo_guard ? 1 : 0; J->out = out;
  if ((J->at = (int *)malloc(NR_HOT * sizeof(int))) &&
      (J->v = (uint16_t *)malloc(NR_HOT * sizeof(uint16_t)))) {
    J->hot = nr_hot(s, J->at, J->v, NR_HOT);
  }
  nr_parallel((s->h + XFA_BH - 1) / XFA_BH, xfa_block, J);
  int ok = !J->bad;
  free(J->at); free(J->v);
  for (int i = 0; i < 16; i++) free(J->buf[i]);
  free(J);
  return ok;
}

/* ============================================================================
 * 6. LUMINANCE-GUIDED 3x3 CHROMA FALSE-COLOUR SUPPRESSION (0.00 detail loss)
 * ============================================================================ */
typedef struct {
  const float *I, *lr, *lb;
  float *aR, *bR, *aB, *bB;
  int w, h;
} GuidedJob1;

static void guided_pass1_row(void *ctx, int y, int worker) {
  (void)worker;
  GuidedJob1 *J = (GuidedJob1 *)ctx;
  const int w = J->w, h = J->h;
  const float eps = 0.001f;
  int ym = y > 0 ? y - 1 : 0, yp = y + 1 < h ? y + 1 : h - 1;
  const float *I0 = J->I + (size_t)ym * w, *I1 = J->I + (size_t)y * w, *I2 = J->I + (size_t)yp * w;
  const float *R0 = J->lr + (size_t)ym * w, *R1 = J->lr + (size_t)y * w, *R2 = J->lr + (size_t)yp * w;
  const float *B0 = J->lb + (size_t)ym * w, *B1 = J->lb + (size_t)y * w, *B2 = J->lb + (size_t)yp * w;
  float *oAR = J->aR + (size_t)y * w, *oBR = J->bR + (size_t)y * w;
  float *oAB = J->aB + (size_t)y * w, *oBB = J->bB + (size_t)y * w;
  for (int x = 0; x < w; x++) {
    int xm = x > 0 ? x - 1 : 0, xp = x + 1 < w ? x + 1 : w - 1;
    float i_v[9] = {I0[xm], I0[x], I0[xp], I1[xm], I1[x], I1[xp], I2[xm], I2[x], I2[xp]};
    float r_v[9] = {R0[xm], R0[x], R0[xp], R1[xm], R1[x], R1[xp], R2[xm], R2[x], R2[xp]};
    float b_v[9] = {B0[xm], B0[x], B0[xp], B1[xm], B1[x], B1[xp], B2[xm], B2[x], B2[xp]};
    float sI = 0.f, sII = 0.f, sR = 0.f, sIR = 0.f, sB = 0.f, sIB = 0.f;
    for (int k = 0; k < 9; k++) {
      float iv = i_v[k];
      sI += iv; sII += iv * iv;
      sR += r_v[k]; sIR += iv * r_v[k];
      sB += b_v[k]; sIB += iv * b_v[k];
    }
    const float inv9 = 1.f / 9.f;
    float mI = sI * inv9, vI = sII * inv9 - mI * mI;
    float mR = sR * inv9, covR = sIR * inv9 - mI * mR;
    float mB = sB * inv9, covB = sIB * inv9 - mI * mB;
    float denom = (vI > 0.f ? vI : 0.f) + eps;
    float ar = covR / denom, br = mR - ar * mI;
    float ab = covB / denom, bb = mB - ab * mI;
    oAR[x] = ar; oBR[x] = br;
    oAB[x] = ab; oBB[x] = bb;
  }
}

typedef struct {
  uint16_t *rgba;
  const float *I, *lr, *lb, *aR, *bR, *aB, *bB;
  int w, h;
} GuidedJob2;

static void guided_pass2_row(void *ctx, int y, int worker) {
  (void)worker;
  GuidedJob2 *J = (GuidedJob2 *)ctx;
  const int w = J->w, h = J->h;
  int ym = y > 0 ? y - 1 : 0, yp = y + 1 < h ? y + 1 : h - 1;
  const float *AR0 = J->aR + (size_t)ym * w, *AR1 = J->aR + (size_t)y * w, *AR2 = J->aR + (size_t)yp * w;
  const float *BR0 = J->bR + (size_t)ym * w, *BR1 = J->bR + (size_t)y * w, *BR2 = J->bR + (size_t)yp * w;
  const float *AB0 = J->aB + (size_t)ym * w, *AB1 = J->aB + (size_t)y * w, *AB2 = J->aB + (size_t)yp * w;
  const float *BB0 = J->bB + (size_t)ym * w, *BB1 = J->bB + (size_t)y * w, *BB2 = J->bB + (size_t)yp * w;
  const float *Ir = J->I + (size_t)y * w, *LR = J->lr + (size_t)y * w, *LB = J->lb + (size_t)y * w;
  uint16_t *o = J->rgba + (size_t)y * w * 4;
  const float inv9 = 1.f / 9.f;
  for (int x = 0; x < w; x++, o += 4) {
    if (o[1] < 16 || o[0] < 8 || o[2] < 8) continue;
    int xm = x > 0 ? x - 1 : 0, xp = x + 1 < w ? x + 1 : w - 1;
    float mAR = (AR0[xm] + AR0[x] + AR0[xp] + AR1[xm] + AR1[x] + AR1[xp] + AR2[xm] + AR2[x] + AR2[xp]) * inv9;
    float mBR = (BR0[xm] + BR0[x] + BR0[xp] + BR1[xm] + BR1[x] + BR1[xp] + BR2[xm] + BR2[x] + BR2[xp]) * inv9;
    float mAB = (AB0[xm] + AB0[x] + AB0[xp] + AB1[xm] + AB1[x] + AB1[xp] + AB2[xm] + AB2[x] + AB2[xp]) * inv9;
    float mBB = (BB0[xm] + BB0[x] + BB0[xp] + BB1[xm] + BB1[x] + BB1[xp] + BB2[xm] + BB2[x] + BB2[xp]) * inv9;
    float iv = Ir[x];
    float fr = mAR * iv + mBR;
    float fb = mAB * iv + mBB;
    /* Preserve exact geometric-mean density (logR+logG+logB)/3 -> 0.00 detail RMS loss */
    float dlg = ((LR[x] - fr) + (LB[x] - fb)) * (1.f / 3.f);
    float g2 = (float)o[1] * expf(opt_cl(dlg, -0.35f, 0.35f));
    float r2 = g2 * expf(opt_cl(fr, -4.f, 4.f));
    float b2 = g2 * expf(opt_cl(fb, -4.f, 4.f));
    o[0] = (uint16_t)(int)opt_cl(r2 + 0.5f, 0.f, 65535.f);
    o[1] = (uint16_t)(int)opt_cl(g2 + 0.5f, 0.f, 65535.f);
    o[2] = (uint16_t)(int)opt_cl(b2 + 0.5f, 0.f, 65535.f);
  }
}

typedef struct {
  const uint16_t *rgba;
  float *I, *lr, *lb;
  int w;
} GuidedPrepJob;

static void guided_prep_row(void *ctx, int y, int worker) {
  (void)worker;
  GuidedPrepJob *J = (GuidedPrepJob *)ctx;
  const int w = J->w;
  const uint16_t *s = J->rgba + (size_t)y * w * 4;
  float *I = J->I + (size_t)y * w, *lr = J->lr + (size_t)y * w, *lb = J->lb + (size_t)y * w;
  for (int x = 0; x < w; x++, s += 4) {
    float g = s[1] > 1 ? (float)s[1] : 1.f;
    float r = s[0] > 1 ? (float)s[0] : 1.f;
    float b = s[2] > 1 ? (float)s[2] : 1.f;
    float lg = logf(g);
    I[x] = lg;
    lr[x] = logf(r) - lg;
    lb[x] = logf(b) - lg;
  }
}

int nr_chroma_guided(uint16_t *rgba, int w, int h) {
  if (!rgba || w < 16 || h < 16) return 0;
  size_t np = (size_t)w * (size_t)h;
  float *I = (float *)malloc(np * sizeof(float));
  float *lr = (float *)malloc(np * sizeof(float));
  float *lb = (float *)malloc(np * sizeof(float));
  float *aR = (float *)malloc(np * sizeof(float));
  float *bR = (float *)malloc(np * sizeof(float));
  float *aB = (float *)malloc(np * sizeof(float));
  float *bB = (float *)malloc(np * sizeof(float));
  if (!I || !lr || !lb || !aR || !bR || !aB || !bB) {
    free(I); free(lr); free(lb); free(aR); free(bR); free(aB); free(bB);
    return 0;
  }
  GuidedPrepJob pj = {rgba, I, lr, lb, w};
  nr_parallel(h, guided_prep_row, &pj);
  GuidedJob1 j1 = {I, lr, lb, aR, bR, aB, bB, w, h};
  nr_parallel(h, guided_pass1_row, &j1);
  GuidedJob2 j2 = {rgba, I, lr, lb, aR, bR, aB, bB, w, h};
  nr_parallel(h, guided_pass2_row, &j2);
  free(I); free(lr); free(lb); free(aR); free(bR); free(aB); free(bB);
  return 1;
}

/* ============================================================================
 * 7. NATIVE PER-ROLL STATIONARY SENSOR DUST & PERSISTENT HOT-PIXEL CALIBRATION
 * ============================================================================ */
enum { SC_MAX_FRAMES = 36 };

struct NRSensorRoll {
  int w, h, map_w, map_h, frames;
  NRHotRoll *hot;
  float *hp_stack[SC_MAX_FRAMES]; /* 1/6-scale tight log-G high-pass per frame */
};

static inline int opt_cl_i(int x, int a, int b) { return x < a ? a : x > b ? b : x; }

static void box_blur_f(const float *src, float *dst, float *tmp, int w, int h, int rad) {
  if (rad <= 0) { memcpy(dst, src, (size_t)w * (size_t)h * sizeof(float)); return; }
  for (int y = 0; y < h; y++) {
    const float *s = src + (size_t)y * w;
    float *t = tmp + (size_t)y * w;
    float sum = 0.f;
    for (int i = -rad; i <= rad; i++) sum += s[opt_cl_i(i, 0, w - 1)];
    float inv = 1.f / (float)(2 * rad + 1);
    for (int x = 0; x < w; x++) {
      t[x] = sum * inv;
      sum += s[opt_cl_i(x + rad + 1, 0, w - 1)] - s[opt_cl_i(x - rad, 0, w - 1)];
    }
  }
  for (int x = 0; x < w; x++) {
    float sum = 0.f;
    for (int j = -rad; j <= rad; j++) sum += tmp[(size_t)opt_cl_i(j, 0, h - 1) * w + x];
    float inv = 1.f / (float)(2 * rad + 1);
    for (int y = 0; y < h; y++) {
      dst[(size_t)y * w + x] = sum * inv;
      sum += tmp[(size_t)opt_cl_i(y + rad + 1, 0, h - 1) * w + x] - tmp[(size_t)opt_cl_i(y - rad, 0, h - 1) * w + x];
    }
  }
}

NRSensorRoll *nr_sensor_roll_begin(int w, int h) {
  if (w < 96 || h < 96) return NULL;
  NRSensorRoll *acc = (NRSensorRoll *)calloc(1, sizeof(*acc));
  if (!acc) return NULL;
  acc->w = w; acc->h = h;
  acc->map_w = w / 6; acc->map_h = h / 6;
  acc->hot = nr_hot_roll_begin(w, h);
  if (!acc->hot) { free(acc); return NULL; }
  return acc;
}

int nr_sensor_roll_add(NRSensorRoll *acc, const NRSensor *s) {
  if (!acc || !s || !s->raw || s->w != acc->w || s->h != acc->h) return 0;
  nr_hot_roll_add(acc->hot, s);
  int slot = acc->frames;
  acc->frames++;
  if (slot >= SC_MAX_FRAMES) return 1; /* keep streaming hot pixels even past 36 frames */

  int mw = acc->map_w, mh = acc->map_h;
  size_t mp = (size_t)mw * (size_t)mh;
  float *lg = (float *)malloc(mp * sizeof(float));
  float *sm = (float *)malloc(mp * sizeof(float));
  float *bg = (float *)malloc(mp * sizeof(float));
  float *tmp = (float *)malloc(mp * sizeof(float));
  if (!lg || !sm || !bg || !tmp) { free(lg); free(sm); free(bg); free(tmp); return 0; }

  for (int by = 0; by < mh; by++) {
    for (int bx = 0; bx < mw; bx++) {
      float sum = 0.f; int cnt = 0;
      for (int dy = 0; dy < 6; dy++) {
        int y = by * 6 + dy;
        const uint16_t *r = s->raw + (size_t)y * s->pitch + bx * 6;
        for (int dx = 0; dx < 6; dx++) {
          int cfa = s->period == 6 ? s->cfa[dy][dx] : s->cfa[dy & 1][dx & 1];
          if (cfa == 1) {
            float v = (float)r[dx] - (float)s->black[dy][dx];
            sum += v > 1.f ? v : 1.f;
            cnt++;
          }
        }
      }
      lg[(size_t)by * mw + bx] = logf(cnt > 0 ? sum / (float)cnt : 1.f);
    }
  }
  /* Tight dust band: smooth r=1 (6px) minus smooth r=7 (42px) — catches sensor dust blobs while ignoring scene gradients */
  box_blur_f(lg, sm, tmp, mw, mh, 1);
  box_blur_f(lg, bg, tmp, mw, mh, 7);
  box_blur_f(bg, lg, tmp, mw, mh, 7); /* 2-pass box ~= Gaussian sigma ~6 */
  for (size_t i = 0; i < mp; i++) sm[i] -= lg[i];
  free(lg); free(bg); free(tmp);
  acc->hp_stack[slot] = sm;
  return 1;
}

int nr_sensor_roll_finish(NRSensorRoll *acc, NRSensorCal *out) {
  if (!acc || !out) return 0;
  memset(out, 0, sizeof(*out));
  int nf = acc->frames < SC_MAX_FRAMES ? acc->frames : SC_MAX_FRAMES;
  out->w = acc->w; out->h = acc->h;
  out->map_w = acc->map_w; out->map_h = acc->map_h;
  out->frames = acc->frames;
  if (nf < 1) return 0;

  /* 1. Extract confirmed persistent hot/dead pixels (>=25% of roll frames, min 3) */
  int min_hits = acc->frames >= 12 ? (acc->frames + 3) / 4 : (acc->frames >= 4 ? 3 : acc->frames);
  int *hot_at = (int *)malloc(sizeof(int) * NR_HOT);
  int8_t *hot_sign = (int8_t *)malloc(sizeof(int8_t) * NR_HOT);
  if (hot_at && hot_sign) {
    out->hot_n = nr_hot_roll_finish(acc->hot, min_hits, hot_at, hot_sign, NR_HOT);
    if (out->hot_n > 0) {
      out->hot_at = (int *)malloc(sizeof(int) * (size_t)out->hot_n);
      if (out->hot_at) memcpy(out->hot_at, hot_at, sizeof(int) * (size_t)out->hot_n);
      else out->hot_n = 0;
    }
  }
  free(hot_at); free(hot_sign);

  /* 2. Build multiplicative stationary sensor dust map (requires >= 6 frames to separate dust from scenes) */
  int mw = acc->map_w, mh = acc->map_h;
  size_t mp = (size_t)mw * (size_t)mh;
  float *gain = (float *)malloc(mp * sizeof(float));
  if (!gain) { nr_sensor_cal_free(out); return 0; }
  for (size_t i = 0; i < mp; i++) gain[i] = 1.f;

  if (nf >= 6) {
    float *raw_drop = (float *)calloc(mp, sizeof(float));
    float *tmp = (float *)malloc(mp * sizeof(float));
    float *sm_drop = (float *)malloc(mp * sizeof(float));
    if (raw_drop && tmp && sm_drop) {
      int my = (int)(mh * 0.11f), mx = (int)(mw * 0.09f);
      float vals[SC_MAX_FRAMES];
      for (int y = my; y < mh - my; y++) {
        for (int x = mx; x < mw - mx; x++) {
          size_t idx = (size_t)y * mw + x;
          int n = 0;
          for (int k = 0; k < nf; k++) if (acc->hp_stack[k]) vals[n++] = acc->hp_stack[k][idx];
          if (n < 6) continue;
          float med = quantile_f(vals, n, 0.50f);
          float p75 = quantile_f(vals, n, 0.75f);
          /* Strict stationary dust shadow: median <= -2.0% AND 75th percentile <= -0.8% (present in >=75% of frames) */
          if (med <= -0.020f && p75 <= -0.008f) {
            float drop = -med;
            if (drop > 0.25f) drop = 0.25f;
            raw_drop[idx] = drop;
          }
        }
      }
      /* Smooth edges slightly (r=1) so gain transitions are C1 seamless */
      box_blur_f(raw_drop, sm_drop, tmp, mw, mh, 1);
      int spots = 0; float max_d = 0.f;
      for (size_t i = 0; i < mp; i++) {
        if (sm_drop[i] > 0.004f) {
          float g = expf(sm_drop[i]);
          if (g > 1.35f) g = 1.35f;
          gain[i] = g;
          spots++;
          float pct = (1.f - 1.f / g) * 100.f;
          if (pct > max_d) max_d = pct;
        }
      }
      out->dust_spots = spots;
      out->max_drop_pct = max_d;
    }
    free(raw_drop); free(tmp); free(sm_drop);
  }
  out->dust_gain = gain;
  return 1;
}

void nr_sensor_roll_free(NRSensorRoll *acc) {
  if (!acc) return;
  nr_hot_roll_free(acc->hot);
  for (int i = 0; i < SC_MAX_FRAMES; i++) free(acc->hp_stack[i]);
  free(acc);
}

void nr_sensor_cal_free(NRSensorCal *cal) {
  if (!cal) return;
  free(cal->dust_gain);
  free(cal->hot_at);
  memset(cal, 0, sizeof(*cal));
}

typedef struct {
  const NRSensor *s;
  const NRSensorCal *cal;
  uint16_t *raw_dst;
} SensorCalApplyJob;

static void sensor_cal_apply_row(void *ctx, int y, int worker) {
  (void)worker;
  SensorCalApplyJob *J = (SensorCalApplyJob *)ctx;
  const NRSensor *s = J->s;
  const NRSensorCal *cal = J->cal;
  const int w = s->w, mw = cal->map_w, mh = cal->map_h;
  const uint16_t *src = s->raw + (size_t)y * s->pitch;
  uint16_t *dst = J->raw_dst + (size_t)y * w;
  if (!cal->dust_gain) { memcpy(dst, src, (size_t)w * sizeof(uint16_t)); return; }
  float fy = ((float)y + 0.5f) / 6.f - 0.5f;
  int y0 = opt_cl_i((int)floorf(fy), 0, mh - 1);
  int y1 = opt_cl_i(y0 + 1, 0, mh - 1);
  float wy = opt_cl(fy - (float)y0, 0.f, 1.f);
  const float *g0 = cal->dust_gain + (size_t)y0 * mw;
  const float *g1 = cal->dust_gain + (size_t)y1 * mw;
  for (int x = 0; x < w; x++) {
    float fx = ((float)x + 0.5f) / 6.f - 0.5f;
    int x0 = opt_cl_i((int)floorf(fx), 0, mw - 1);
    int x1 = opt_cl_i(x0 + 1, 0, mw - 1);
    float wx = opt_cl(fx - (float)x0, 0.f, 1.f);
    float g = (g0[x0] * (1.f - wx) + g0[x1] * wx) * (1.f - wy) +
              (g1[x0] * (1.f - wx) + g1[x1] * wx) * wy;
    if (g <= 1.0005f) { dst[x] = src[x]; continue; }
    float bl = (float)s->black[y % 6][x % 6];
    float v = (float)src[x] - bl;
    float fixed = v > 0.f ? bl + v * g : (float)src[x];
    if (fixed > (float)s->white) fixed = (float)s->white;
    dst[x] = (uint16_t)(int)(fixed + 0.5f);
  }
}

int nr_sensor_cal_apply(const NRSensor *s, const NRSensorCal *cal, uint16_t *raw_dst) {
  if (!s || !s->raw || !cal || !raw_dst || s->w != cal->w || s->h != cal->h) return 0;
  const int w = s->w, h = s->h;
  /* 1. Multi-threaded multiplicative stationary sensor dust restoration in 14-bit linear space */
  SensorCalApplyJob aj = {s, cal, raw_dst};
  nr_parallel(h, sensor_cal_apply_row, &aj);
  /* 2. Unconditional persistent hot/dead pixel repair using 4 same-CFA neighbors */
  if (cal->hot_n > 0 && cal->hot_at) {
    int step = s->period == 6 ? 6 : 2;
    for (int i = 0; i < cal->hot_n; i++) {
      int pos = cal->hot_at[i];
      int y = pos / w, x = pos % w;
      if (y < step || y >= h - step || x < step || x >= w - step) continue;
      float q[4] = {
        (float)raw_dst[(size_t)y * w + (x - step)],
        (float)raw_dst[(size_t)y * w + (x + step)],
        (float)raw_dst[(size_t)(y - step) * w + x],
        (float)raw_dst[(size_t)(y + step) * w + x]
      };
      float lo = fminf(fminf(q[0], q[1]), fminf(q[2], q[3]));
      float hi = fmaxf(fmaxf(q[0], q[1]), fmaxf(q[2], q[3]));
      float mid = 0.5f * (q[0] + q[1] + q[2] + q[3] - lo - hi);
      raw_dst[(size_t)y * w + x] = (uint16_t)(int)(opt_cl(mid + 0.5f, 0.f, (float)s->white));
    }
  }
  return 1;
}
