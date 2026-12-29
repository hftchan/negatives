// orient_cli <orient.bin> : for each line on stdin "in.ppm" (a positive, or a negative with -n: "-n in.ppm out.ppm") prints 4 log likelihoods and the picture's box. -p instead of -n only makes the positive. "-r n" then n lines of 4 numbers and a hand rotation (255 none): rotations and how sure. Used by the mini PC and by the tests.
#include "orient.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static uint8_t *ppm(const char *f, int *w, int *h) { FILE *p = fopen(f, "rb"); int m; if (!p) return NULL; if (fscanf(p, "P6 %d %d %d", w, h, &m) != 3 || m != 255 || *w < 2 || *h < 2 || *w > 8192 || *h > 8192) { fclose(p); return NULL; } fgetc(p); uint8_t *b = malloc((size_t)*w * *h * 3); if (b && fread(b, 3, (size_t)*w * *h, p) != (size_t)*w * *h) { free(b); b = NULL; } fclose(p); return b; }
int main(int c, char **v) {
  FILE *f = c > 1 ? fopen(v[1], "rb") : NULL; if (!f) return 2; fseek(f, 0, SEEK_END); const size_t n = (size_t)ftell(f); rewind(f); uint8_t *d = malloc(n); if (!d || fread(d, 1, n, f) != n) return 2; fclose(f); NOrient *o = no_open(d, n); if (!o) { fprintf(stderr, "not the weights\n"); return 2; }
  char l[8192];
  while (fgets(l, sizeof l, stdin)) { l[strcspn(l, "\r\n")] = 0; if (!strncmp(l, "-r ", 3)) { const int k = atoi(l + 3); if (k < 1 || k > 100000) return 2; float *p = malloc(sizeof(float) * k * 5); uint8_t *r = malloc(k * 2); if (!p || !r) return 2;
      for (int i = 0; i < k; i++) { int h; if (!fgets(l, sizeof l, stdin) || sscanf(l, "%f %f %f %f %d", p + i * 4, p + i * 4 + 1, p + i * 4 + 2, p + i * 4 + 3, &h) != 5) return 2; r[k + i] = (uint8_t)h; }
      if (!no_roll(k, p, r + k, r, p + k * 4)) return 2;
      for (int i = 0; i < k; i++) { printf("%d %.3f\n", r[i], p[k * 4 + i]); }
      fflush(stdout); free(p); free(r); continue; }
    char *in = l, *to = NULL; const int quick = !strncmp(l, "-p ", 3), neg = quick || !strncmp(l, "-n ", 3); if (neg) { in += 3; to = strchr(in, '\t'); if (to) *to++ = 0; }
    int w, h; uint8_t *b = ppm(in, &w, &h); float p[4] = {0}, x[4] = {0, 0, 1, 1}; if (!b) { printf("error\n"); fflush(stdout); continue; }
    if (neg) { no_positive(b, w, h, 3, b, x); if (to) { FILE *q = fopen(to, "wb"); if (q) { fprintf(q, "P6\n%d %d\n255\n", w, h); fwrite(b, 3, (size_t)w * h, q); fclose(q); } } }
    if (!quick && !no_look(o, b, w, h, 3, p)) printf("error\n"); else printf("%.4f %.4f %.4f %.4f %.4f %.4f %.4f %.4f\n", p[0], p[1], p[2], p[3], x[0], x[1], x[2], x[3]); fflush(stdout); free(b); }
  no_close(o); free(d); return 0; }
