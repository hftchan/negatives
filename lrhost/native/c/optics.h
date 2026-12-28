// optics.h — Sensor forensics, optical calibration, film dust repair, and adaptive Scan Detail.
// Pure C99, zero external dependencies beyond native.h (nr_parallel, nr_hot, nr_even, nr_xfilm_place).
#pragma once
#include <stddef.h>
#include <stdint.h>
#include "native.h"

#ifdef __cplusplus
extern "C" {
#endif

/* ============================================================================
 * 1. Persistent Roll-Wide Sensor Defect Map (Hot / Warm / Dead / Cold Pixels)
 * Streaming O(1)-memory accumulator across a roll + sorted merge with nr_hot.
 * ============================================================================ */
typedef struct NRHotRoll NRHotRoll;

NRHotRoll *nr_hot_roll_begin(int w, int h);
int nr_hot_roll_add(NRHotRoll *acc, const NRSensor *s);
int nr_hot_roll_finish(NRHotRoll *acc, int min_hits, int *at, int8_t *sign, int most);
void nr_hot_roll_free(NRHotRoll *acc);

/* Merges persistent roll-wide defect coordinates with single-frame nr_hot().
   Computes each persistent pixel's 4-neighbor same-CFA median for `s`.
   Output `at` (y * w + x) is strictly sorted ascending and deduplicated. */
int nr_hot_merge(const NRSensor *s, const int *persist_at, int persist_n,
                 int *at, uint16_t *value, int most);

/* ============================================================================
 * 2. Decentered 2D Lateral Chromatic Aberration (12-float Brown-Conrady Model)
 * Ready to pass straight into Metal / GLES 3.2 / WebGL2 dev_color_k uniforms.
 *   u = (x - 0.5*w) / rmax,  v = (y - 0.5*h) / rmax,  r2 = u*u + v*v
 *   p = { tx, ty, s, k, px, py } (pixels)
 *   dx(u,v) = tx + s*u + k*u*r2 + px*(3*u*u + v*v) + 2*py*u*v
 *   dy(u,v) = ty + s*v + k*v*r2 + 2*px*u*v + py*(u*u + 3*v*v)
 * ============================================================================ */
typedef struct {
  float r[6];             /* Red channel shift relative to Green */
  float b[6];             /* Blue channel shift relative to Green */
  float corner_rb[4];     /* Measured corner R-B separation: TL, TR, BL, BR (px) */
  int tiles_used;         /* High-contrast tiles used in IRLS fit */
} NRCA;

int nr_ca_fit(const uint16_t *rgba, int w, int h, NRCA *out);
int nr_ca_apply(const uint16_t *src, uint16_t *dst, int w, int h, const NRCA *ca);

/* ============================================================================
 * 3. Rebate-Only 2D Quadratic Flat-Field / Backlight Illumination Calibration
 * Samples strictly from clear film rebates (never scene content).
 *   gain_c(u, v) = clamp(exp(-(c0*u + c1*v + c2*u*u + c3*u*v + c4*v*v)), 0.75, 1.35)
 *   Normalized so gain_c(0, 0) = 1.0 at sensor center.
 * ============================================================================ */
typedef struct {
  float c[3][5];          /* Per-channel quadratic log-illumination coeffs [u, v, u2, uv, v2] */
  int patches;            /* Total clear-rebate patches used */
  float rmse_before;      /* Rebate uniformity RMSE before correction */
  float rmse_after;       /* Rebate uniformity RMSE after correction */
} NRFlat;

typedef struct NRFlatRoll NRFlatRoll;

NRFlatRoll *nr_flat_begin(void);
int nr_flat_add(NRFlatRoll *acc, const uint16_t *rgba, int w, int h);
int nr_flat_finish(NRFlatRoll *acc, NRFlat *out);
void nr_flat_free(NRFlatRoll *acc);

int nr_flat_rebate(const uint16_t *rgba, int w, int h, NRFlat *out);
int nr_flat_apply(uint16_t *rgba, int w, int h, const NRFlat *flat);

/* ============================================================================
 * 4. Physics-Gated Film Dust, Hair, Fibre & Scratch Repair (nr_dust v4)
 * Works on C-41, Harman Phoenix 200, and B&W (is_bw = 1).
 * strength: 0.0 (off) .. 1.0 (full repair; 0.70 recommended default).
 * ============================================================================ */
typedef struct {
  int mask_pixels;
  int speck_count;
  int hair_count;
  int rejected_edges;     /* Architectural edges/ledges vetoed by symmetry gate */
} NRDustStats;

/* Supports src == dst (in-place). mask_out is optional (w * h bytes, 0 or 1). */
int nr_dust_repair(const uint16_t *src, uint16_t *dst, int w, int h,
                   float strength, int is_bw, uint8_t *mask_out, NRDustStats *stats);

/* What finished files get: the lens's colour fringes (skipped when the photo has too little detail to measure them), then dust and hairs that lie
   on a plain background. One photo at a time, for the memory. dust: 0 when nothing was repaired */
void nr_clean(uint16_t *rgba, int w, int h, int is_bw, int *lens, int *dust);

/* ============================================================================
 * 5. Grain-Aware Radially-Adaptive Scan Detail + HaloGuard (CPU/Metal Parity)
 * halo_guard: 0 = classic xfilm, 1 = 3x3 overshoot clamp + radial corner boost.
 * ============================================================================ */
int nr_xfilm_adaptive(const NRSensor *s, float detail, int halo_guard, uint16_t *out);

/* ============================================================================
 * 6. Luminance-Guided 3x3 Chroma False-Colour Suppression (0.00 detail loss)
 * Filters log(R/G) and log(B/G) guided by log(G) while preserving geometric
 * mean (R*G*B)^(1/3). In-place on linear uint16 RGBA; called in nr_clean().
 * ============================================================================ */
int nr_chroma_guided(uint16_t *rgba, int w, int h);

/* ============================================================================
 * 7. Native Per-Roll Sensor Dust & Persistent Hot-Pixel Calibration
 * Learns stationary sensor/backlight dust transmission shadows (1/6-scale
 * multiplicative gain map) and recurring defective sensor coordinates per roll
 * without blurring or affecting moving scene content.
 * ============================================================================ */
typedef struct {
  int w, h;               /* Full sensor dimensions (e.g. 6246 x 4170) */
  int map_w, map_h;       /* 1/6-scale dust gain map dimensions (e.g. 1041 x 695) */
  int frames;             /* Number of roll frames accumulated */
  int dust_spots;         /* Verified stationary dust pixels corrected */
  float max_drop_pct;     /* Deepest stationary dust shadow (%) */
  float *dust_gain;       /* map_w * map_h multiplicative gain (>= 1.0, clamped <= 1.35) */
  int hot_n;              /* Confirmed persistent hot/dead pixel coordinates */
  int *hot_at;            /* Sorted y * w + x pixel indices */
} NRSensorCal;

typedef struct NRSensorRoll NRSensorRoll;

NRSensorRoll *nr_sensor_roll_begin(int w, int h);
int nr_sensor_roll_add(NRSensorRoll *acc, const NRSensor *s);
int nr_sensor_roll_finish(NRSensorRoll *acc, NRSensorCal *out);
void nr_sensor_roll_free(NRSensorRoll *acc);
void nr_sensor_cal_free(NRSensorCal *cal);

/* Applies multiplicative stationary sensor dust restoration + unconditional
   persistent hot-pixel repair into raw_dst (w * h uint16, pitch == w). */
int nr_sensor_cal_apply(const NRSensor *s, const NRSensorCal *cal, uint16_t *raw_dst);

#ifdef __cplusplus
}
#endif
