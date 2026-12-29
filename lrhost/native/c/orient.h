// Which way up is this photo? A small vision transformer (weights in orient.bin) looks at a positive picture in all four rotations;
// then the whole roll is read as one strip of film. Plain C, no libraries, the same answer on every device.
#pragma once
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct NOrient NOrient;
/// data: the bytes of orient.bin. They are not copied and must stay until no_close (a mapped file is best). NULL if they are not those weights
NOrient *no_open(const void *data, size_t size);
void no_close(NOrient *);
/// rgb: 8-bit sRGB positive, 3 or 4 bytes a pixel. logp[r]: how likely (natural log) the photo is upright after r quarter turns to the right. 0 = out of memory
int no_look(const NOrient *, const uint8_t *rgb, int w, int h, int stride, float logp[4]);
/// The photos of a roll in the order they were scanned. logp: 4 a photo (all 0: nothing known). hand: a rotation you set yourself, or 255.
/// rot: the best rotation of each; sure: how likely that one is, 0...1
int no_roll(int n, const float *logp, const uint8_t *hand, uint8_t *rot, float *sure);
/// A negative as a clear small positive for the grids. rgb and out: w*h*stride bytes, may be the same. box (may be NULL): the picture inside the film border, as fractions left, top, right, bottom
void no_positive(const uint8_t *rgb, int w, int h, int stride, uint8_t *out, float box[4]);
/// What you changed on a photo, from its saved settings (the Lua table the engine keeps): 1 light or colour, 2 the crop, 4 the white balance (temperature: as shot, 0 if you do not know it)
int no_touched(const char *settings, double temperature, double tint);
/// Where one film ends and the next begins. film: the film each photo was found to be on, in the order of the scans (-1: not known). mark: what you said yourself, 1 a film starts here, 2 none starts here, 0 nothing.
/// out: 0, 1, 2... for each photo. A start you set replaces a found one up to three photos away. Returns how many films
int no_films(int n, const int *film, const uint8_t *mark, int *out);
#ifdef __cplusplus
}
#endif
