// film_cli: develops the small pictures of a whole roll with Film Lab 2, all automatic. For the mini PC and the tests. One command a line on stdin, one answer a line:
//   scan <raw>\t<scan file>\t<picture file>   measures a raw file and keeps a small picture in camera colour. "ok w h", or "error"
//   film <n>  then n lines "<camera> <scan file>" or "<camera>@<seconds> <scan file>" (when it was scanned), in the order they were taken   learns the film(s). n lines "film left top right bottom <values>", then nothing; "error" lines for scans that say nothing
//   draw <picture file>\t<out.ppm>\t<values>   the picture as it comes out. "ok w h"
#include "native.h"
#include "film.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
enum { SMALL = 1100, THUMB = 512 };
static const float SRGB[9] = {2.034193f, -.727420f, -.306766f, -.228827f, 1.231750f, -.002922f, -.008565f, -.153273f, 1.161839f}; // from ProPhoto
static int put(const char *f, const void *a, size_t n, const void *b, size_t m) { FILE *o = fopen(f, "wb"); if (!o) return 0; int ok = fwrite(a, 1, n, o) == n && (!m || fwrite(b, 1, m, o) == m); return !fclose(o) && ok; }
static int scan(char *raw, const char *to, const char *pic) {
  char js[4096]; NRRaw *r = nr_raw_open(raw, js, sizeof js); if (!r) return 0;
  int crop[4] = {0, 0, 0, 0}, w = 0, h = 0, ok = 0; const char *p = strstr(js, "\"crop\":["); if (!p || sscanf(p + 8, "%d,%d,%d,%d", crop, crop + 1, crop + 2, crop + 3) != 4) { nr_raw_close(r); return 0; }
  uint16_t *m = nr_raw_shrink(r, crop, SMALL, &w, &h); nr_raw_close(r); if (!m) return 0;
  NFScan *s = calloc(1, sizeof *s); int size[2] = {0, 0}; uint16_t *t = nr_pic_shrink(m, w, h, THUMB, size, size + 1);
  if (s && t) { nf_scan(m, w, h, NULL, s); ok = put(to, s, sizeof *s, NULL, 0) && put(pic, size, sizeof size, t, (size_t)size[0] * size[1] * 8); }
  if (ok) printf("ok %d %d %d\n", size[0], size[1], strstr(js, "X-T4") || strstr(js, "X-T3") || strstr(js, "X-Pro3") || strstr(js, "X100V") || strstr(js, "X-S10") || strstr(js, "X-E4") ? 1 : 0);
  free(s); free(t); free(m); return ok;
}
static int film(int n) {
  if (n < 1 || n > 5000) return 0;
  NFScan *s = calloc((size_t)n, sizeof *s); int *cam = calloc((size_t)n * 2, sizeof(int)); double *when = calloc((size_t)n, sizeof *when); NFPhoto *p = calloc((size_t)n, sizeof *p); char l[4096]; int ok = s && cam && p && when;
  for (int i = 0; i < n; i++) { int at = 0; if (!fgets(l, sizeof l, stdin)) { ok = 0; break; } l[strcspn(l, "\r\n")] = 0; if (!ok) continue; if (sscanf(l, "%d@%lf %n", cam + i, when + i, &at) < 2 || !at) { at = 0; when[i] = 0; if (sscanf(l, "%d %n", cam + i, &at) < 1 || !at) continue; } FILE *f = fopen(l + at, "rb"); if (f) { if (fread(s + i, sizeof *s, 1, f) != 1) memset(s + i, 0, sizeof *s); fclose(f); } }
  if (ok) { nf_film_timed(s, cam, when, n, NULL, 0, p, cam + n); for (int i = 0; i < n; i++) { double v[NF_VALUES]; nf_save(p + i, v); printf("%d %.4f %.4f %.4f %.4f", cam[n + i], s[i].edge.rect[0], s[i].edge.rect[1], s[i].edge.rect[2], s[i].edge.rect[3]); for (int k = 0; k < NF_VALUES; k++) printf(" %.6g", v[k]); printf("\n"); } }
  free(s); free(cam); free(p); free(when); return ok;
}
static int draw(const char *pic, const char *to, char *text) {
  double v[NF_VALUES]; int k = 0, size[2]; for (char *q = strtok(text, " "); q && k < NF_VALUES; q = strtok(NULL, " ")) v[k++] = atof(q);
  NFPhoto p; if (!nf_load(v, k, &p)) return 0;
  FILE *f = fopen(pic, "rb"); if (!f) return 0; if (fread(size, sizeof size, 1, f) != 1 || size[0] < 1 || size[1] < 1 || size[0] > THUMB || size[1] > THUMB) { fclose(f); return 0; }
  enum { N = 49 }; const size_t n = (size_t)size[0] * size[1]; uint16_t *m = malloc(n * 8); float *t = malloc(n * 12), *lut = malloc(sizeof(float) * N * N * N * 3), gain[3], curve[NR_T]; uint8_t *o = malloc(n * 3); int ok = m && t && lut && o && fread(m, 8, n, f) == n; fclose(f);
  if (ok) { nf_bake(&p, N, gain, curve, lut); NRPlan pl; memset(&pl, 0, sizeof pl); pl.n[0] = pl.n[1] = pl.n[2] = 1e6f; pl.M[0] = gain[0]; pl.M[4] = gain[1]; pl.M[8] = gain[2]; pl.e = 1; pl.rgb[0] = pl.rgb[1] = pl.rgb[2] = curve; pl.N = N; pl.gamma = 1; pl.amount = 1; pl.to[0] = pl.to[4] = pl.to[8] = pl.from[0] = pl.from[4] = pl.from[8] = 1; pl.lut = lut; pl.sat = 1;
    nr_cut(m, size[0], size[1], 0, 0, size[0], size[1], size[0], size[1], t); nr_render(&pl, t, t, n); nr_space(t, n, SRGB, 0, 8, 3, o); char head[40]; ok = put(to, head, (size_t)sprintf(head, "P6\n%d %d\n255\n", size[0], size[1]), o, n * 3); }
  if (ok) printf("ok %d %d\n", size[0], size[1]);
  free(m); free(t); free(lut); free(o); return ok;
}
int main(void) {
  static char l[16384];
  while (fgets(l, sizeof l, stdin)) { l[strcspn(l, "\r\n")] = 0; int ok = 0; if (!strncmp(l, "film ", 5)) ok = film(atoi(l + 5)); else if (strlen(l) > 5) { char *a = l + 5, *b = strchr(a, '\t'), *c = NULL; if (b) { *b++ = 0; if ((c = strchr(b, '\t'))) *c++ = 0; } if (c) ok = !strncmp(l, "scan ", 5) ? scan(a, b, c) : !strncmp(l, "draw ", 5) ? draw(a, b, c) : 0; }
    if (!ok) printf("error\n");
    fflush(stdout); }
  return 0;
}
