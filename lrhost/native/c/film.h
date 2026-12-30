// Film Lab 2: camera-scanned colour negatives to accurate colour. One implementation for iOS and Android.
// How and why: lrhost/docs/COLOUR-RESEARCH.md. No code from other converters; numbers in film_data.h carry their own credit.
#pragma once
#include <stdint.h>
#include "native.h"
#ifdef __cplusplus
extern "C" {
#endif
#define NF_GRID_W 36
#define NF_GRID_H 26
#define NF_GRID (NF_GRID_W * NF_GRID_H)
#define NF_FEAT 16
enum { NF_LOOK_ACCURATE = 0, NF_LOOK_KODAK = 1, NF_LOOK_FUJI = 2, NF_LOOKS = 3 };
enum { NF_MODEL_GENERAL = 0, NF_MODEL_KODAK = 1, NF_MODELS = 2 };
/* The clear film edge of one scan. sides: how many edges agreed (0 = none found). rect: the picture inside the edges, 0..1 */
typedef struct { float rim[3], rect[4]; int sides; float side[4][3]; int has[4]; float top, bright[3]; } NFEdge; // top, bright: green level and colour of the brightest part
/* What a roll of film taught us. axis: red then blue, three numbers each. model: which film family fits */
typedef struct { float rim[3], axis[6]; int model, frames, rejected; } NFRoll;                    // model in: 3 * camera (0 any, 1 Fujifilm X-T4). out: + film family (0 unsure, 1 Kodak, 2 Japanese Fujifilm)
/* Tools added in 4.0. They are stored apart from the recipe (as text, see nf_tools), so older versions of the app still open the photo, without them.
   on: 0 = none of this. tone: 2 = Shadows, Whites and Blacks work on the finished print (4.0), 0 = as before */
#define NF_POINTS 16
#define NF_LIGHTS 12
typedef struct { int kind; float x, y, x2, y2, feather, exposure, warmth, tint; } NFLight;   // kind 1: ellipse (x2, y2: its half width and height), 2: gradient from x, y (all) to x2, y2 (nothing), 3: everything outside an ellipse
typedef struct {
  int on, tone, n[4], lights;
  float x[4][NF_POINTS], y[4][NF_POINTS], slope[4][NF_POINTS];  // curves: all, red, green, blue; on the screen's own scale, 0..1
  float mix[8][3], vibrance;                                // red, orange, yellow, green, aqua, blue, purple, magenta: hue, saturation, brightness; -1..1
  float vignette, middle, clarity, mask, sharp, radius, grain, even;
  // the word "real" (1: grain as sharp as the picture, not as soft as the scanning lens left it) is for the apps: it chooses how the sensor is read (NR_TEXTURE off)
  NFLight light[NF_LIGHTS];
} NFTools;
int nf_tools(NFTools *t, const char *text);                 // NULL or "": none. 0: not readable, then there are none
/* Everything one photo needs. All sliders are 0 when untouched */
typedef struct {
  float rim[3], axis[6], light[2];                          // light: this photo's own light colour, red and blue
  int model, look, bw;
  float exposure;                                           // stops
  float pivot, range;                                       // middle density of this photo and how much its range is squeezed (1 = not)
  float contrast, highlights, shadows, blacks;              // -1..1
  float warmth, tint, lightAmount;                          // -1..1, -1..1, 0..1 (how much of `light` is taken out)
  float shadowWarmth, highlightWarmth;                      // -1..1: print filters that act only in the dark or bright part
  float saturation, skies, stone, leaves;                   // -1..1: overall, and three natural colours on their own
  float lookLess;                                           // 0..1: how much of the paper's own character is left out
  float whites, shadowTint, highlightTint;                  // -1..1: faded or glowing whites; green to magenta in only the dark or bright part
  float detail;                                             // -1..: how much lens blur is taken out of a full-size picture, 0.7 * (1 + detail). Not colour: used by raw.cpp
  float dust, fringe, chroma, grain;                         // dust/fringe: -1 off, 0 follow export, 1 on. Noise controls: 0..1
  int legacy;                                              // 0: this renderer. 1, 2 or 3: a recipe made with that version keeps its look
  NFTools tools;
} NFPhoto;
/* im: half-float RGBA camera colour, uncropped */
int nf_edge(const uint16_t *im, int w, int h, NFEdge *out);
/* one common film edge for a roll: photos whose edge is missing or odd get the roll's. returns how many had their own */
int nf_roll_edge(NFEdge *e, int n);
/* densities over the film edge on a small grid inside rect; out: NF_GRID * 3 */
void nf_grid(const uint16_t *im, int w, int h, const float rect[4], const float rim[3], float *out);
/* grids: n * NF_GRID * 3; use: n flags (0 = leave this photo out). light: n * 2 */
void nf_roll(const float *grids, const unsigned char *use, int n, NFRoll *roll, float *light);
/* known: the same film learned earlier from a whole roll, or null. Used when there are only a few photos now */
void nf_roll_known(const float *grids, const unsigned char *use, int n, const NFPhoto *known, NFRoll *roll, float *light);
/* starting exposure for one photo from its grid; range: 1 = keep the negative's own contrast */
void nf_expose(const float *grid, NFPhoto *p);
/* the user tapped something that should be grey; d: its density over the film edge */
void nf_grey(NFPhoto *p, const float d[3]);
/* One scan, measured once and kept: its film edge and the picture's densities. crop: where to look (null = inside the film edges) */
typedef struct { NFEdge edge; float grid[NF_GRID * 3]; } NFScan;                // grid here is before the film edge is taken off
int nf_scan(const uint16_t *im, int w, int h, const float *crop, NFScan *out);
/* A folder of scans in the order they were taken, which may hold several films. Finds where the film changes, learns each film
   from all its photos and fills in everything but the sliders. camera: per photo, 0 any, 1 Fujifilm X-T4 sensor. film: per photo, which roll it is on (may be null) */
int nf_film(const NFScan *s, const int *camera, int n, NFPhoto *out, int *film);
/* the same, remembering: known holds one photo of every film learned before from eight photos or more */
int nf_film_known(const NFScan *s, const int *camera, int n, const NFPhoto *known, int nk, NFPhoto *out, int *film);
/* the same, also using when each photo was scanned: see nf_rolls_timed */
int nf_film_timed(const NFScan *s, const int *camera, const double *when, int n, const NFPhoto *known, int nk, NFPhoto *out, int *film);
/* Which roll each photo is on, in the order they were taken. Used internally before fitting curves: two rolls of the same make usually differ a little in the colour of
   the clear film edge. film: from nf_film, may be null. Gives the number of rolls. Rolls developed together can look the same; those stay together */
int nf_rolls(const NFScan *s, const int *film, int n, int *roll);
/* the same, also using when each photo was scanned (seconds, 0 where not known; may be null): changing the roll takes longer than moving to the next photo */
int nf_rolls_timed(const NFScan *s, const int *film, const double *when, int n, int *roll);
/* The same thing as a row of numbers, which is how it is stored and synced: [0] is the renderer version, then the fields through grain */
#define NF_VERSION 4
#define NF_VALUES 40
#define NF_PREVIOUS 36
#define NF_FIRST 31                                          // the first version had no more than this; the rest is 0 then
int nf_load(const double *v, int n, NFPhoto *p);                 // 0 = not one of ours
void nf_save(const NFPhoto *p, double *v);
/* ready-made styles for colour (bw 0) and black and white (bw 1). They set the look and the sliders, never exposure or how much of the light is corrected */
#define NF_STYLES 11
const char *nf_style_name(int bw, int i);
void nf_style(NFPhoto *p, int i);
/* a recipe made with an older version moves to this version's colours, keeping its sliders */
void nf_renew(NFPhoto *p);
/* print p like `from`. On the same film (1) also with the same light and exposure, so the same thing in both photos gets the same colour; else (0) only its look */
int nf_match(NFPhoto *p, const NFPhoto *from);
/* the renderer's tables; any of them may be null, and p too when only the curve is wanted. curve: NR_T values, encoded transmission to table position. gain: what camera colour is multiplied by. lut: 3*N^3, encoded ProPhoto */
void nf_bake(const NFPhoto *p, int N, float gain[3], float *curve, float *lut);
/* one colour through the whole recipe: density over the film edge to linear sRGB (reference for tests) */
void nf_colour(const NFPhoto *p, const float d[3], float out[3]);
/* what the light and detail tools need, or NULL without any. im: the whole picture, half-float RGBA camera colour; crop: 0..1, for the vignette. nr_finish_free() */
NRFinish *nf_finish(const NFPhoto *p, const uint16_t *im, int w, int h, const float crop[4]);
/* the colour tools on one finished colour, linear sRGB. Used by nf_colour */
void nf_print_tone(const NFPhoto *p, float o[3]);
void nf_print_colour(const NFTools *t, int bw, float o[3]);
float nf_curve(const NFTools *t, int which, float x);         // one curve, to draw it. 0 all, 1 red, 2 green, 3 blue
/* density a print needs less or more: stops of the print to density over the film edge, around this photo's middle; grey: per colour, for a neutral change */
float nf_stop(const NFPhoto *p, float grey[3]);
#ifdef __cplusplus
}
#endif
