/*
 * negatives_cli.c — Native multi-threaded Film Lab 2.3 + Optics/Dust CLI Studio
 * Optimized for Windows 11 x64 (Ryzen 7 8845HS 8C/16T AVX2/FMA, 32 GB RAM) & Linux/macOS.
 * Shares the exact same C/C++ engine (film.c, xfilm.c, optics.c, render.c, xtrans.c, raw.cpp)
 * as iOS, iPadOS, Android 17, and WebAssembly.
 */
#include "native.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <ctype.h>
#include <sys/stat.h>
#ifdef HAVE_TIFF
#include <tiffio.h>
#endif

static double now_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return ts.tv_sec * 1000.0 + ts.tv_nsec * 1e-6;
}

static int write_ppm(const char *path, const uint8_t *rgb, int w, int h, int bits) {
  FILE *f = fopen(path, "wb");
  if (!f) return 0;
  fprintf(f, "P6\n%d %d\n%d\n", w, h, bits == 16 ? 65535 : 255);
  if (bits == 16) {
    /* PPM 16-bit is big-endian */
    size_t n = (size_t)w * h * 3;
    const uint16_t *u = (const uint16_t *)rgb;
    uint8_t *be = (uint8_t *)malloc(n * 2);
    if (!be) { fclose(f); return 0; }
    for (size_t i = 0; i < n; i++) {
      be[2 * i] = (uint8_t)(u[i] >> 8);
      be[2 * i + 1] = (uint8_t)(u[i] & 0xFF);
    }
    size_t wr = fwrite(be, 1, n * 2, f);
    free(be);
    return fclose(f) == 0 && wr == n * 2;
  } else {
    size_t n = (size_t)w * h * 3;
    size_t wr = fwrite(rgb, 1, n, f);
    return fclose(f) == 0 && wr == n;
  }
}

/* ProPhoto RGB -> sRGB linear 3x3 matrix */
static const float PRO_TO_SRGB[9] = {
   2.034193f, -0.727420f, -0.306766f,
  -0.228827f,  1.231750f, -0.002922f,
  -0.008565f, -0.153273f,  1.161839f
};

#ifdef HAVE_TIFF
static int write_tiff(const char *path, const void *rgb, int w, int h, int bits) {
  TIFF *tif = TIFFOpen(path, "w");
  if (!tif) return 0;
  TIFFSetField(tif, TIFFTAG_IMAGEWIDTH, (uint32_t)w);
  TIFFSetField(tif, TIFFTAG_IMAGELENGTH, (uint32_t)h);
  TIFFSetField(tif, TIFFTAG_SAMPLESPERPIXEL, 3);
  TIFFSetField(tif, TIFFTAG_BITSPERSAMPLE, bits);
  TIFFSetField(tif, TIFFTAG_ORIENTATION, ORIENTATION_TOPLEFT);
  TIFFSetField(tif, TIFFTAG_PLANARCONFIG, PLANARCONFIG_CONTIG);
  TIFFSetField(tif, TIFFTAG_PHOTOMETRIC, PHOTOMETRIC_RGB);
  if (TIFFIsCODECConfigured(COMPRESSION_ADOBE_DEFLATE)) { /* not every libtiff has it */
    TIFFSetField(tif, TIFFTAG_COMPRESSION, COMPRESSION_ADOBE_DEFLATE);
    TIFFSetField(tif, TIFFTAG_PREDICTOR, PREDICTOR_HORIZONTAL);
    TIFFSetField(tif, TIFFTAG_ZIPQUALITY, 6);
  } else TIFFSetField(tif, TIFFTAG_COMPRESSION, COMPRESSION_NONE);
  TIFFSetField(tif, TIFFTAG_ROWSPERSTRIP, TIFFDefaultStripSize(tif, (uint32_t)(w * 3 * (bits / 8))));
  uint8_t icc[NR_ICC]; int iccn = nr_icc(PRO_TO_SRGB, 0, "sRGB", icc);
  if (iccn > 0) TIFFSetField(tif, TIFFTAG_ICCPROFILE, (uint32_t)iccn, icc);
  TIFFSetField(tif, TIFFTAG_SOFTWARE, "Negatives Film Lab 2.3");
  size_t stride = (size_t)w * 3 * (bits / 8);
  const uint8_t *p = (const uint8_t *)rgb;
  int ok = 1;
  for (int y = 0; y < h; y++) {
    if (TIFFWriteScanline(tif, (void *)(p + (size_t)y * stride), (uint32_t)y, 0) < 0) {
      ok = 0; break;
    }
  }
  if (!TIFFFlush(tif)) ok = 0;
  TIFFClose(tif);
  return ok;
}
#endif

/* Dust and a hair on a plain sky must go; short bright ledges on a wall full of them must stay */
static int dust_test(void) {
  enum { N = 720 };
  uint16_t *a = (uint16_t *)malloc(sizeof(uint16_t) * N * N * 4), *b = (uint16_t *)malloc(sizeof(uint16_t) * N * N * 4);
  uint32_t rng = 7;
  int left = 0, harm = 0, ok = a && b;
  for (int y = 0; ok && y < N; y++) for (int x = 0; x < N; x++) {
    int hair = abs(x - 200 - (y - 300) / 4) <= 1 && y >= 270 && y < 330, speck = hypotf((float)(x - 120), (float)(y - 480)) < 3.5f;
    int ledge = x >= 420 && x < 600 && (x / 45) % 2 && y >= 200 && y < 520 && y % 36 < 5;
    rng = rng * 1664525u + 1013904223u;
    float grain = 1.f + .06f * ((float)(rng >> 16) / 65536.f - .5f), dark = hair || speck || ledge ? .45f : 1.f;
    const float base[3] = {9000.f, 6000.f, 3000.f};
    for (int c = 0; c < 3; c++) a[(y * N + x) * 4 + c] = (uint16_t)(base[c] * dark * grain);
    a[(y * N + x) * 4 + 3] = (uint16_t)(ledge ? 2 : hair || speck);
  }
  NRDustStats st;
  ok = ok && nr_dust_repair(a, b, N, N, .7f, 0, NULL, &st);
  for (int i = 0; ok && i < N * N; i++) {
    if (a[4 * i + 3] == 1 && b[4 * i + 1] < 5000) left++;
    if (a[4 * i + 3] == 2 && b[4 * i + 1] != a[4 * i + 1]) harm++;
  }
  /* In-place is the path used for exports. Check both that and the
     optional mask against the out-of-place repair above. */
  uint8_t *mask = (uint8_t *)malloc(N * N);
  NRDustStats inplace;
  ok = ok && mask && nr_dust_repair(a, a, N, N, .7f, 0, mask, &inplace);
  int count = 0;
  for (int i = 0; ok && i < N * N; i++) {
    if (mask[i] > 1 || (a[4 * i + 3] == 2 && mask[i])) ok = 0;
    count += mask[i];
  }
  ok = ok && count > 0 && count == st.mask_pixels && count == inplace.mask_pixels &&
       st.speck_count == inplace.speck_count && st.hair_count == inplace.hair_count &&
       st.rejected_edges == inplace.rejected_edges && !memcmp(a, b, sizeof(*a) * N * N * 4);
  /* No-op settings leave no stale mask or statistics, even after a repair. */
  ok = ok && nr_dust_repair(a, a, N, N, 0, 1, mask, &inplace) && !inplace.mask_pixels &&
       !memcmp(a, b, sizeof(*a) * N * N * 4);
  for (int i = 0; ok && i < N * N; i++) if (mask[i]) ok = 0;
  free(mask); free(a); free(b);
  if (!ok || left > 8 || harm) { fprintf(stderr, "FAIL: dust repair left %d dust pixels, changed %d wall pixels\n", left, harm); return 0; }
  printf("PASS dust and hair repaired on sky, wall untouched\n");
  return 1;
}

static int run_self_test(void) {
  printf("=== Negatives Film Lab 2.3 Native Engine Self-Test ===\n");
  /* 1. Film Lab 2.3 ABI, save/load, NaN resilience, styles, and LUT parity */
  NFPhoto p;
  memset(&p, 0, sizeof(p));
  p.rim[0] = 0.80f; p.rim[1] = 0.45f; p.rim[2] = 0.24f;
  p.axis[0] = 0.f; p.axis[1] = 1.18f; p.axis[2] = 0.f;
  p.axis[3] = 0.f; p.axis[4] = 0.88f; p.axis[5] = 0.f;
  p.model = 4; p.range = 1.0f; p.pivot = 0.48f; p.lightAmount = 0.75f;

  double vals[NF_VALUES];
  nf_save(&p, vals);
  NFPhoto p2;
  if (!nf_load(vals, NF_VALUES, &p2)) { fprintf(stderr, "FAIL: nf_load roundtrip\n"); return 1; }

  /* Cinema style Audit check */
  NFPhoto st = p2;
  nf_style(&st, 4);
  if (st.look != NF_LOOK_KODAK || fabsf(st.shadowWarmth - (-0.50f)) > 1e-5f) {
    fprintf(stderr, "FAIL: Cinema style mismatch (look=%d sw=%.3f)\n", st.look, st.shadowWarmth);
    return 1;
  }

  /* Extreme out-of-range slider NaN safety */
  NFPhoto fuzz = p2;
  fuzz.bw = 1; fuzz.warmth = 500.f; fuzz.tint = -500.f; fuzz.saturation = 1e5f;
  float dtest[3] = {0.5f, 0.5f, 0.5f}, out3[3] = {0};
  nf_colour(&fuzz, dtest, out3);
  for (int c = 0; c < 3; c++) {
    if (!isfinite(out3[c]) || out3[c] < 0.f || out3[c] > 1.f) {
      fprintf(stderr, "FAIL: NaN/OOB on extreme slider fuzz (%f)\n", out3[c]);
      return 1;
    }
  }

  /* Synthetic night black check */
  float night[NF_GRID * 3];
  for (int i = 0; i < NF_GRID * 3; i++) night[i] = (i < (NF_GRID / 8) * 3) ? 0.6f : 0.01f;
  NFPhoto np;
  memset(&np, 0, sizeof(np));
  np.rim[0] = np.rim[1] = np.rim[2] = 1.f;
  np.axis[1] = 1.f; np.axis[4] = 1.f; np.model = 3; np.range = 1.f;
  nf_expose(night, &np);
  float zero[3] = {0, 0, 0}, ink[3] = {0};
  nf_colour(&np, zero, ink);
  double nb = 255.0 * (ink[1] <= 0.0031308 ? 12.92 * ink[1] : 1.055 * pow(ink[1], 1.0 / 2.4) - 0.055);
  if (!(nb > 1.0 && nb < 15.0)) {
    fprintf(stderr, "FAIL: nightBlack out of range: %.2f\n", nb);
    return 1;
  }
  printf("PASS Film Lab 2.3 ABI, Cinema style, NaN fuzz, nightBlack=%.2f/255\n", nb);

  /* 2. Bake 33^3 LUT for all 3 looks & check speed + finiteness */
  float gain[3], curve[NR_T];
  float *lut = (float *)malloc(33 * 33 * 33 * 3 * sizeof(float));
  if (!lut) return 1;
  for (int lk = 0; lk < NF_LOOKS; lk++) {
    p2.look = lk;
    double t0 = now_ms();
    nf_bake(&p2, 33, gain, lk == 0 ? curve : NULL, lut);
    double dt = now_ms() - t0;
    for (int i = 0; i < 33 * 33 * 33 * 3; i++) {
      if (!isfinite(lut[i]) || lut[i] < -1e-4f || lut[i] > 1.0001f) {
        fprintf(stderr, "FAIL: LUT look %d non-finite/OOB at %d (%f)\n", lk, i, lut[i]);
        free(lut);
        return 1;
      }
    }
    printf("PASS nf_bake 33^3 look=%d in %.2f ms\n", lk, dt);
  }
  free(lut);

  /* 3. X-Trans adaptive Scan Detail + HaloGuard flat-field exactness + Optics smoke test */
  static const unsigned char base[6][6] = {
    {1,2,1,1,0,1},{0,1,0,2,1,2},{1,2,1,1,0,1},
    {1,0,1,1,2,1},{2,1,2,0,1,0},{1,0,1,1,2,1}
  };
  const int W = 192, H = 128;
  uint16_t *raw = (uint16_t *)malloc((size_t)W * H * sizeof(uint16_t));
  uint16_t *dem = (uint16_t *)malloc((size_t)W * H * 4 * sizeof(uint16_t));
  if (!raw || !dem) return 1;
  const float lv[3] = {5000.f, 3000.f, 900.f};
  for (int y = 0; y < H; y++) for (int x = 0; x < W; x++)
    raw[y * W + x] = (uint16_t)(1022 + lv[base[y % 6][x % 6]]);
  /* Inject 1 hot pixel */
  raw[40 * W + 60] = 15000;
  NRSensor S;
  memset(&S, 0, sizeof(S));
  S.raw = raw; S.pitch = W; S.w = W; S.h = H; S.period = 6; S.white = 16383;
  S.mul[0] = S.mul[1] = S.mul[2] = 1.f;
  S.scale[0] = S.scale[1] = S.scale[2] = 1.f / 65535.f;
  memcpy(S.cfa, base, 36);
  for (int y = 0; y < 6; y++) for (int x = 0; x < 6; x++) S.black[y][x] = 1022;

  if (!nr_xfilm_adaptive(&S, 0.70f, 1, dem)) { fprintf(stderr, "FAIL: nr_xfilm_adaptive\n"); return 1; }
  for (int i = 0; i < W * H; i++) {
    for (int c = 0; c < 3; c++) {
      if (fabsf((float)dem[4 * i + c] - lv[c]) > 2.f) {
        fprintf(stderr, "FAIL: xfilm_adaptive flat error at %d ch %d: got %u want %.0f\n", i, c, dem[4 * i + c], lv[c]);
        return 1;
      }
    }
  }
  NRDustStats ds;
  if (!nr_dust_repair(dem, dem, W, H, 0.75f, 0, NULL, &ds) || ds.mask_pixels != 0) {
    fprintf(stderr, "FAIL: nr_dust_repair flat-field false positive (%d)\n", ds.mask_pixels);
    return 1;
  }
  if (!dust_test()) return 1;
  NRHotRoll *hr = nr_hot_roll_begin(W, H);
  for (int k = 0; k < 4; k++) nr_hot_roll_add(hr, &S);
  int hat[16]; int8_t hsign[16];
  int hn = nr_hot_roll_finish(hr, 3, hat, hsign, 16);
  nr_hot_roll_free(hr);
  if (hn != 1 || hat[0] != 40 * W + 60) {
    fprintf(stderr, "FAIL: nr_hot_roll expected 1 at %d got %d (%d)\n", 40 * W + 60, hn, hn > 0 ? hat[0] : -1);
    return 1;
  }
  /* Dust and faulty pixels measured from the roll (sensorcal text) */
  char text[400]; int spots = 0, pixels = 0, n = snprintf(text, sizeof text, "NRCAL 2 %d %d\nH 60 40 1\nS 4 3 5 5", W, H);
  for (int k = 0; k < 25; k++) n += snprintf(text + n, sizeof text - n, " %d", k % 5 % 4 && k / 5 % 4 ? 500 : 0);
  snprintf(text + n, sizeof text - n, "\n");
  for (int y = 24; y < 42; y++) for (int x = 30; x < 48; x++) { int i = y * W + x; raw[i] = (uint16_t)(1022.f + (raw[i] - 1022.f) * expf(-.05f)); }
  if (!nr_cal_apply(&S, raw, text, &spots, &pixels) || pixels != 1 || spots != 1) { fprintf(stderr, "FAIL: nr_cal_apply %d spots %d pixels\n", spots, pixels); return 1; }
  if (fabsf((float)raw[40 * W + 60] - 1022.f - lv[base[40 % 6][60 % 6]]) > 3.f || fabsf((float)raw[30 * W + 38] - 1022.f - lv[base[0][38 % 6]]) > .02f * lv[base[0][38 % 6]]) {
    fprintf(stderr, "FAIL: nr_cal_apply left %u and %u\n", raw[40 * W + 60], raw[30 * W + 38]); return 1; }
  free(raw); free(dem);
  printf("PASS X-Trans adaptive HaloGuard, nr_hot_roll, nr_cal_apply, nr_dust_repair\n");

  double bw = nr_bench_memcpy(32u << 20, 8);
  printf("PASS Hardware check: nr_cores=%d, memcpy=%.1f GB/s\n", nr_cores, bw);
  printf("ALL SELF-TESTS PASSED.\n");
  return 0;
}

static int output_format(const char *name) {
  const char *ext = strrchr(name, '.');
  char lower[6] = {0};
  if (!ext || strlen(ext) >= sizeof(lower)) return 0;
  for (int i = 0; ext[i]; ++i) lower[i] = (char)tolower((unsigned char)ext[i]);
  if (!strcmp(lower, ".ppm")) return 1;
#ifdef HAVE_TIFF
  if (!strcmp(lower, ".tif") || !strcmp(lower, ".tiff")) return 2;
#endif
  return 0;
}
static float number(const char *arg, float lo, float hi, int integer) {
  char *end;
  float x = strtof(arg, &end);
  if (end == arg || *end || !isfinite(x) || x < lo || x > hi || (integer && x != truncf(x))) {
    fprintf(stderr, "Expected %s value from %g to %g.\n", integer ? "an integer" : "a numeric", lo, hi);
    exit(2);
  }
  return x;
}

static int chroma, grain;
static float highlights, shadows; /* 0: those of the style */
static char *sensor_cal; /* measurements of the roll (sensorcal text), or none */
static int develop_one(const char *in_path, const char *out_path, int look, int style,
                       float detail, int do_ca, int do_flat, float dust_str, int force_bw,
                       int has_exp, float exposure, int has_con, float contrast, int bits) {
  char jbuf[4096];
  double t0 = now_ms();
  NRRaw *raw = nr_raw_open(in_path, jbuf, sizeof(jbuf));
  if (!raw) { fprintf(stderr, "Error opening %s: %s\n", in_path, jbuf); return 1; }
  if (sensor_cal) {
    int spots, pixels;
    if (nr_raw_calibrate(raw, sensor_cal, &spots, &pixels)) printf("Sensor: %d dust spots and %d faulty pixels corrected\n", spots, pixels);
    else fprintf(stderr, "The sensor measurements do not fit this camera and were not used.\n");
  }

  NRSensor S;
  int w = 0, h = 0;
  float scale[3] = {1.f / 65535.f, 1.f / 65535.f, 1.f / 65535.f};
  uint16_t *full = NULL;
  int owned_full = 0;
  if (nr_raw_sensor(raw, &S) && S.period == 6) {
    full = (uint16_t *)malloc((size_t)S.w * S.h * 8);
    if (full && nr_xfilm_adaptive(&S, detail, 2, full)) {
      w = S.w; h = S.h; memcpy(scale, S.scale, sizeof(scale)); owned_full = 1;
    } else { free(full); full = NULL; }
  }
  if (!full) {
    const uint16_t *ro = nr_raw_full(raw, NR_BAYER_FIX + NR_FILM + (int)(detail * 100.f + 0.5f), &w, &h, scale);
    if (!ro) { nr_raw_close(raw); fprintf(stderr, "Error demosaicing %s\n", in_path); return 1; }
    full = (uint16_t *)malloc((size_t)w * h * 8);
    if (!full) { nr_raw_close(raw); return 1; }
    memcpy(full, ro, (size_t)w * h * 8);
    owned_full = 1;
  }
  double t_dem = now_ms();

  if (do_flat) {
    NRFlat fl;
    if (nr_flat_rebate(full, w, h, &fl) && nr_flat_apply(full, w, h, &fl)) {
      printf("  Rebate flat-field: %d patches, RMSE %.4f -> %.4f\n", fl.patches, fl.rmse_before, fl.rmse_after);
    } else fprintf(stderr, "Warning: Flat field unavailable for this frame.\n");
  }
  if (do_ca) {
    NRCA ca;
    if (nr_ca_fit(full, w, h, &ca) && nr_ca_apply(full, full, w, h, &ca)) {
      printf("  Lateral CA (%d tiles): corners R-B [%.2f, %.2f, %.2f, %.2f] px corrected\n",
             ca.tiles_used, ca.corner_rb[0], ca.corner_rb[1], ca.corner_rb[2], ca.corner_rb[3]);
    } else fprintf(stderr, "Warning: Chromatic aberration correction unavailable for this frame.\n");
  }

  /* Measure film on a downsampled half-float copy of the (optionally flat-fielded) image */
  int sw = 0, sh = 0;
  int full_crop[4] = {0, 0, w, h};
  uint16_t *full_h = nr_full_half(full, w, scale, full_crop);
  uint16_t *sm = full_h ? nr_pic_shrink(full_h, w, h, 1100, &sw, &sh) : nr_raw_shrink(raw, full_crop, 1100, &sw, &sh);
  free(full_h);
  if (!sm) { if (owned_full) free(full); nr_raw_close(raw); return 1; }
  NFScan scan;
  nf_scan(sm, sw, sh, NULL, &scan);
  free(sm);

  int cam = strstr(jbuf, "X-T4") || strstr(jbuf, "X-T3") || strstr(jbuf, "X-Pro3") ? 1 : 0;
  NFPhoto photo;
  int film_idx = 0;
  if (!nf_film(&scan, &cam, 1, &photo, &film_idx)) {
    fprintf(stderr, "Could not analyse this frame.\n");
    free(full); nr_raw_close(raw); return 1;
  }
  if (force_bw && !photo.bw) {
    photo.bw = 1; photo.warmth = 0;
    /* Recompute silver-halide exposure on density grid relative to film edge */
    float dg[NF_GRID * 3];
    for (int i = 0; i < NF_GRID; i++)
      for (int c = 0; c < 3; c++)
        dg[3 * i + c] = scan.grid[3 * i + c] + log10f(fmaxf(photo.rim[c], 1e-5f));
    nf_expose(dg, &photo);
  }
  photo.look = look;
  if (style >= 0 && style < NF_STYLES) nf_style(&photo, style);
  if (has_exp) photo.exposure += exposure;
  if (has_con) photo.contrast = contrast;
  if (highlights != 0) photo.highlights = highlights;
  if (shadows != 0) photo.shadows = shadows;

  if (dust_str > 0.f) {
    NRDustStats ds;
    if (nr_dust_repair(full, full, w, h, dust_str, photo.bw, NULL, &ds)) {
      printf("  Dust/Hair repair: %d specks, %d hairs (%d px), %d edges protected\n",
             ds.speck_count, ds.hair_count, ds.mask_pixels, ds.rejected_edges);
    } else fprintf(stderr, "Warning: Dust repair unavailable for this frame.\n");
  }

  if (!nr_denoise(full,w,h,chroma,grain)) { free(full); nr_raw_close(raw); return 1; }
  /* Bake 97^3 high-precision export LUT & develop */
  float gain[3], curve[NR_T];
  float *lut = (float *)malloc(97 * 97 * 97 * 3 * sizeof(float));
  if (!lut) { if (owned_full) free(full); nr_raw_close(raw); return 1; }
  nf_bake(&photo, 97, gain, curve, lut);

  /* Build NRPlan (Film Lab 2 plain mode: camera gain -> curve -> 97^3 ProPhoto LUT -> sRGB) */
  NRPlan pl;
  memset(&pl, 0, sizeof(pl));
  pl.n[0] = pl.n[1] = pl.n[2] = 1e6f;
  pl.M[0] = gain[0]; pl.M[4] = gain[1]; pl.M[8] = gain[2];
  pl.e = 1.f;
  pl.rgb[0] = pl.rgb[1] = pl.rgb[2] = curve;
  pl.N = 97; pl.gamma = 1; pl.gamut = 0; pl.amount = 1.f;
  pl.to[0] = pl.to[4] = pl.to[8] = 1.f;
  pl.from[0] = pl.from[4] = pl.from[8] = 1.f;
  pl.lut = lut;
  pl.sat = 1.f;

  NRDevelop dev;
  memset(&dev, 0, sizeof(dev));
  dev.px = full; dev.w = w; dev.h = h;
  memcpy(dev.scale, scale, sizeof(scale));
  dev.crop[0] = 0; dev.crop[1] = 0; dev.crop[2] = w; dev.crop[3] = h;
  dev.W = w; dev.H = h;
  memcpy(dev.M, PRO_TO_SRGB, sizeof(PRO_TO_SRGB));
  dev.curve = 0; dev.bits = bits; dev.stride = 3;

  size_t out_bytes = (size_t)w * h * 3 * (bits / 8);
  uint8_t *out = (uint8_t *)malloc(out_bytes);
  if (!out) { free(lut); if (owned_full) free(full); nr_raw_close(raw); return 1; }
  if (!nr_develop(&dev, &pl, out, NULL)) {
    fprintf(stderr, "Error developing %s\n", in_path);
    free(out); free(lut); if (owned_full) free(full); nr_raw_close(raw); return 1;
  }

  int wrote = 0;
#ifdef HAVE_TIFF
  if (output_format(out_path) == 2) wrote = write_tiff(out_path, out, w, h, bits);
  else
#endif
  wrote = write_ppm(out_path, out, w, h, bits);

  double t_end = now_ms();
  if (!wrote) { fprintf(stderr, "Failed to write %s\n", out_path); remove(out_path); }
  else printf("Developed %s -> %s (%dx%d %dbit, bw=%d, look=%d): demosaic %.0f ms, total %.0f ms\n",
         in_path, out_path, w, h, bits, photo.bw, photo.look, t_dem - t0, t_end - t0);

  free(out); free(lut);
  if (owned_full) free(full);
  nr_raw_close(raw);
  return wrote ? 0 : 1;
}

int main(int argc, char **argv) {
  if (argc < 2 || !strcmp(argv[1], "--help") || !strcmp(argv[1], "-h")) {
    printf("Negatives Film Lab 2.3 Native CLI (16-thread AVX2/FMA)\n"
           "Usage:\n"
           "  negatives-cli --self-test\n"
           "  negatives-cli develop <in.raf> <out.tif|out.ppm> [--look accurate|kodak|fuji] [--style 0..10, 10 is NLP-like]\n"
           "                        [--detail 0..100] [--colour-noise 0..100] [--smooth-grain 0..100] [--ca] [--flat] [--dust 0..1] [--bw] [--exposure EV] [--contrast -1..1] [--highlights -1..1] [--shadows -1..1] [--bits 8|16]\n"
           "                        [--sensor roll.cal]   sensor dust and faulty pixels the mini PC measured for this roll\n");
    return 0;
  }
  if (!strcmp(argv[1], "--self-test")) return run_self_test();
  if (!strcmp(argv[1], "develop") && argc >= 4) {
    struct stat existing;
    if (!output_format(argv[3]) || stat(argv[3], &existing) == 0) {
      fprintf(stderr, "Choose a new output path ending in .ppm or a supported TIFF extension.\n");
      return 2;
    }
    int look = 0, style = -1, do_ca = 0, do_flat = 0, force_bw = 0, bits = 16, has_exp = 0, has_con = 0;
    float detail = 0.70f, dust = 0.f, exposure = 0.f, contrast = 0.f;
    for (int i = 4; i < argc; i++) {
      if (!strcmp(argv[i], "--look") && i + 1 < argc) {
        const char *l = argv[++i];
        if (strcmp(l, "accurate") && strcmp(l, "fuji") && strcmp(l, "kodak")) { fprintf(stderr, "Unknown look.\n"); return 2; }
        look = !strcmp(l, "kodak") ? 1 : !strcmp(l, "fuji") ? 2 : 0;
      } else if (!strcmp(argv[i], "--style") && i + 1 < argc) style = (int)number(argv[++i], 0, NF_STYLES - 1, 1);
      else if (!strcmp(argv[i], "--detail") && i + 1 < argc) detail = number(argv[++i], 0, 100, 0) / 100.f;
      else if (!strcmp(argv[i], "--colour-noise") && i+1 < argc) chroma = (int)number(argv[++i],0,100,1);
      else if (!strcmp(argv[i], "--smooth-grain") && i+1 < argc) grain = (int)number(argv[++i],0,100,1);
      else if (!strcmp(argv[i], "--ca")) do_ca = 1;
      else if (!strcmp(argv[i], "--flat")) do_flat = 1;
      else if (!strcmp(argv[i], "--dust") && i + 1 < argc) dust = number(argv[++i], 0, 1, 0);
      else if (!strcmp(argv[i], "--bw")) force_bw = 1;
      else if (!strcmp(argv[i], "--highlights") && i + 1 < argc) highlights = number(argv[++i], -1, 1, 0);
      else if (!strcmp(argv[i], "--shadows") && i + 1 < argc) shadows = number(argv[++i], -1, 1, 0);
      else if (!strcmp(argv[i], "--sensor") && i + 1 < argc) {
        FILE *f = fopen(argv[++i], "rb"); size_t n = 0;
        if (!f || !(sensor_cal = (char *)calloc(1, 1u << 20)) || !(n = fread(sensor_cal, 1, (1u << 20) - 1, f))) { fprintf(stderr, "Cannot read %s\n", argv[i]); return 2; }
        fclose(f);
      }
      else if (!strcmp(argv[i], "--exposure") && i + 1 < argc) { exposure = number(argv[++i], -2, 2, 0); has_exp = 1; }
      else if (!strcmp(argv[i], "--contrast") && i + 1 < argc) { contrast = number(argv[++i], -1, 1, 0); has_con = 1; }
      else if (!strcmp(argv[i], "--bits") && i + 1 < argc) {
        bits = (int)number(argv[++i], 8, 16, 1);
        if (bits != 8 && bits != 16) { fprintf(stderr, "Use 8 or 16 bits.\n"); return 2; }
      } else { fprintf(stderr, "Unknown or incomplete option %s\n", argv[i]); return 2; }
    }
    return develop_one(argv[2], argv[3], look, style, detail, do_ca, do_flat, dust, force_bw, has_exp, exposure, has_con, contrast, bits);
  }
  fprintf(stderr, "Unknown command. Use --help.\n");
  return 1;
}
