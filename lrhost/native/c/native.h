// Everything the Swift side can call: raw files (LibRaw), picture maths, the plug-in's Lua, ImageMagick, JPEG XL and the kept copy of the mini PC's files.
#pragma once
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
/* ---- cores ---- */
extern int nr_cores;                                        // how many threads one job may use
void nr_parallel(int n, void (*f)(void *ctx, int i, int worker), void *ctx);
void nr_parallel_n(int n, int max_workers, void (*f)(void *ctx, int i, int worker), void *ctx);
double nr_bench_memcpy(size_t bytes, int iters);            // true non-elided CPU memory bandwidth (GB/s)
/* ---- raw files: any number may be open at once ---- */
typedef struct NRRaw NRRaw;
typedef struct {
  const uint16_t *raw;                                      // top-left visible pixel (offset by top_margin*pitch + left_margin)
  const uint16_t *base;                                     // allocation start of raw_image
  size_t base_bytes;                                        // total byte size of raw_image buffer
  size_t base_offset;                                       // byte offset from base to raw
  int pitch, w, h, period;                                  // period: 6 for X-Trans, 2 for Bayer
  unsigned char cfa[6][6];
  unsigned black[6][6];
  unsigned white;
  float mul[3], scale[3], cam[3][3];
  int crop[4];
} NRSensor;
NRRaw *nr_raw_open(const char *path, char *json, int cap);  // json: what the file is, or {"error":...} with NULL returned
void nr_cal_dir(const char *dir);                           // where the measured dust and faulty pixels of the rolls are (<dir>/<roll>.cal); every photo opened after this is corrected
int nr_raw_calibrate(NRRaw *, const char *text, int *spots, int *pixels);  // the same with a given text (nr_cal_apply in optics.h)
#define NR_MARKS 200                                        // how many dust marks and hairs one photo may have
int nr_raw_marks(NRRaw *, const char *text);                // from now on this photo is without the dust and hairs in this text (NULL or "": as scanned); returns how many were repaired. The format is in optics.c, 7
int nr_raw_sensor(NRRaw *, NRSensor *out);                  // zero-copy sensor view for GPU pipelines; 1 = ok
uint16_t *nr_raw_shrink(NRRaw *, const int crop[4], int maxlong, int *w, int *h);   // half-float RGBA, averaged; free()
uint16_t *nr_pic_shrink(const uint16_t *in, int w, int h, int maxlong, int *ow, int *oh); // half-float RGBA -> smaller half-float RGBA; free()
uint8_t *nr_raw_pack(NRRaw *, int tw, int th, uint32_t **tiles, int *ntiles, size_t *size);   // sensor data, losslessly compressed
const uint16_t *nr_raw_full(NRRaw *, int best, int *w, int *h, float scale[3]);     // every pixel in colour: 4 x 16 bit, value * scale = camera colour; valid until close
int nr_xtrans(const uint16_t *raw, int pitch, int w, int h, const unsigned char cfa[6][6], const unsigned black[6][6], const float mul[3], const float cam[3][3], int passes, uint16_t *out);   // X-Trans sensor values to 4 x 16 bit; 0: not possible
int nr_bayer(const uint16_t *raw, int pitch, int w, int h, const unsigned char cfa[2][2], const unsigned black[2][2], const float mul[3], int best, uint16_t *out);  // Bayer sensor values to 4 x 16 bit; 0: not possible
#define NR_TEXTURE 512 // v4 grain-aware detail response
#define NR_CLEAN 1024                                       // added to `best`, for finished files from X-Trans film scans: also lens colour fringes, dust and hairs (nr_clean in optics.h)
#define NR_GREY 2048                                        // with NR_CLEAN: a black and white film
// Per-photo processing bits. Keep in step with Film.swift and Film.kt.
#define NR_DUST 4096
#define NR_FRINGE 8192
#define NR_BAYER_FIX 16384
#define NR_CHROMA_STEP 32768
#define NR_GRAIN_STEP 4194304
typedef struct { int hot, calibrated, spots, dust, lens; } NRScanReport;
int nr_raw_report(NRRaw *, NRScanReport *out);
#define NR_FILM 2                                           // for `best` of nr_raw_full: this plus 0 to 100 (how much of the lens blur is taken out) gives the scanned-film method below, where the sensor allows it
int nr_xfilm(const NRSensor *, float detail, uint16_t *out);  // X-Trans sensor values of a film scan to 4 x 16 bit; detail 0 to 1; 0: not possible
#define NR_HOT 4096
int nr_hot(const NRSensor *, int *at, uint16_t *value, int most);  // faulty pixels: where (y * w + x) and what to use instead; returns how many
int nr_xfilm_place(const unsigned char cfa[6][6], int *sy, int *sx);
int nr_xfilm_setup(const NRSensor *, float *weights, float *gain);  // the same for a GPU. weights: [as scanned, blur removed][y % 6 * 6 + x % 6][7 x 7][colour], 10584 in all; gain: white balance and evening, [y % 12][x % 12]; 0: not possible
void nr_even(const uint16_t *raw, int pitch, int w, int h, const unsigned char cfa[6][6], const unsigned black[6][6], unsigned white, float gain[12][12], float level[3]);  // evens out pixels of one colour that differ, by place in 12 x 12
void nr_raw_close(NRRaw *);
/* ---- picture maths ---- */
#define NR_T 4098                                           // length of every 1D table (4096 steps, plus two)
/* Light and detail tools, made by nf_finish in tools.c. Everything here changes the light that falls through the negative, before the colour table, as an
   enlarger does: dodge and burn, vignette, clarity, contrast mask, sharpness, grain. Places are parts of the whole, uncropped picture */
typedef struct {
  int w, h, bw, bh;                                         // sizes of the two maps
  float *light;                                             // w * h * 3: stops of light per colour (log2)
  float *base;                                              // bw * bh * 2: a and b; a * L + b is how bright the surroundings are, with edges kept. L: log2 of the light through the film
  float gain[3], grey[3];                                   // camera colour to light; how much each colour moves for one step of grey
  float clarity, mask, middle, sharp, grain, even, radius;  // radius: pixels of the full-size file
} NRFinish;
#define NR_FLAT .12f                                        // log2 of light between neighbours: below this only grain, above the other a contour
#define NR_CONTOUR .50f
/* Even grain. Printed, the grain of these films is the same from 2.5 stops under to 3 stops over the right exposure, but twice as strong at 4.3 stops
   under and five times near clear film, where the film hardly answers to light any more (measured on flat parts of 30 scans, 5565 patches). THIN is the
   part of it that is too much: 0 where log2 of the light through the film is below DENSE, NR_THIN at clear film */
#define NR_THIN .8f
#define NR_THIN_DENSE -1.318f
#define NR_THIN_CLEAR -.256f
#define NR_CLUMP 6.f                                        // how far apart grains lie in a 26 megapixel scan of 35 mm film, in pixels
void nr_finish_free(NRFinish *);
void nr_finish_part(const NRFinish *, float *rgb, int w, int h, const float place[4]);  // camera colour of a small picture, without sharpness and grain. place: left, top, right, bottom
typedef struct { float n[3], M[9], e; const float *curve, *main, *rgb[3]; int H, S, V, srgb; const float *hsv; int N, gamma, gamut; float amount, to[9], from[9]; const float *lut; float sat; /* 1: as is, below 0: black and white */ const NRFinish *fin; /* or NULL */ } NRPlan;
void nr_half(const uint16_t *in, float *out, size_t n);
void nr_spline(const double *pts, int count, float *out);   // O(N) natural cubic spline from [x0,y0,...] in 0..255 -> NR_T floats
void nr_cut(const uint16_t *im, int w, int h, int x0, int y0, int cw, int ch, int W, int H, float *out);
void nr_render(const NRPlan *, const float *in, float *out, size_t n);              // camera colour -> encoded ProPhoto; in == out allowed
void nr_space(const float *in, size_t n, const float M[9], int curve, int bits, int stride, void *out);  // curve: 0 sRGB, 1 2.2, 2 1.8; bits 8 or 16
#define NR_ICC 3072
int nr_icc(const float M[9], int curve, const char *name, uint8_t out[NR_ICC]);   // the colour profile that goes with nr_space; returns its length
typedef struct { const uint16_t *px; int w, h; float scale[3]; int crop[4], rot, W, H; float sharpen; float M[9]; int curve, bits, stride; int area[4]; } NRDevelop;   // W, H: size of the turned result. area: the whole picture inside px (left, top, width, height; all 0: px itself), which NRFinish measures from
/* How many pixels have each brightness: 256 each for red, green, blue and brightness. im: half-float RGBA camera colour, uncropped. M, curve: as in nr_space. clip: how many of the pixels counted are pure black and pure white in each of the three colours */
int nr_histogram(const NRPlan *, const uint16_t *im, int w, int h, const float crop[4], const float M[9], int curve, unsigned out[1024], unsigned clip[6]);
int nr_develop(const NRDevelop *, const NRPlan *, void *out, volatile float *done);
uint16_t *nr_full_half(const uint16_t *px, int w, const float scale[3], const int crop[4]);   // part of nr_raw_full's picture as half-float RGBA; free()
/* ---- the plug-in's Lua ---- */
extern char nr_root[1100];                                  // /state, /plugin and /host live in this folder
int nr_real(const char *path, char *out);                   // plug-in path -> real path; 0 when it is none of those
typedef char *(*NRHost)(const char *op, const char *a, const char *b);  // result: malloc'd or NULL
void nr_lua_open(NRHost);
const char *nr_lua_eval(const char *src);                   // "+text" or "-error"
void nr_lua_close(void);
/* ---- ImageMagick, inside this program ---- */
void nr_magick_start(void);
int nr_magick(int argc, char **argv, char **error);         // 0 = fine; error is malloc'd text or NULL
void nr_magick_forget(const char *key);
uint8_t *nr_inflate(const uint8_t *b, size_t n, size_t *out);  // zlib
/* ---- JPEG XL ---- */
uint8_t *nr_jxl(const void *px, int w, int h, int bits, float distance, int lossless, int effort, const uint8_t *icc, size_t iccn, const uint8_t *exif, size_t exifn, size_t *n);
/* ---- the mini PC and what is kept of it (see net.c) ---- */
typedef struct { char *p; size_t n; int code; } NRReply;    // code 0: not reachable; free p
typedef NRReply (*NRHttpFn)(const char *method, const char *url, const char *body, size_t n);
typedef int (*NRFileFn)(const char *url, const char *to);
void nr_net_set_http(NRHttpFn http_fn, NRFileFn file_fn);   // optional native HTTPS transport (URLSession on iOS)
int nr_net_start(const char *data, const char *server, int local);
const char *nr_net_server(void); int nr_net_set(const char *address);
void nr_net_offline(int on); int nr_net_is_offline(void);
int nr_net_cached(const char *path);                        // 1 if local copy exists in m/
NRReply nr_net_get(const char *path);                       // kept copy first, renewed quietly
NRReply nr_net_state(void);                                 // local-first: instant if cached, syncs in background
int nr_net_later(const char *path, const char *key, const char *b, size_t n);
NRReply nr_net_post(const char *path, const char *b, size_t n);
NRReply nr_net_ask(const char *method, const char *path, const char *b, size_t n, int ms);
int nr_net_upload(const char *path, const char *file);        // http only: status code, 0 = did not arrive
int nr_net_file(const char *path, const char *to);          // straight to a file; 1 = done
int nr_net_file_until(const char *path, const char *to, const volatile int *stop); // the same; ends early, without a file, once *stop is not 0
void nr_net_flush(void);
#ifdef __cplusplus
}
#endif
#include "film.h"
#include "optics.h"
#include "orient.h"
