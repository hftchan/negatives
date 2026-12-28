// Paired with native/test/build.sh audit. Use an odd size and enough
// high-entropy data to force growth of the encoder's initial output buffer.
#include "native.h"
#include <assert.h>
#include <jxl/decode.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void check(int bits, int lossless) {
  const int w = 791, h = 515;
  const size_t bytes = (size_t)w * h * 3 * (bits / 8);
  uint8_t *rgb = malloc(bytes), *back = malloc(bytes);
  assert(rgb && back);
  uint32_t rng = 19;
  for (size_t i = 0; i < bytes; i++) {
    rng = rng * 1664525u + 1013904223u;
    rgb[i] = (uint8_t)(rng >> 24);
  }
  uint8_t icc[NR_ICC], decoded[NR_ICC];
  const size_t iccn = nr_icc(NULL, 2, "ProPhoto RGB", icc);
  const uint8_t exif[] = {'I','I',42,0,8,0,0,0,0,0,0,0,0,0};
  size_t n = 0;
  uint8_t *data = nr_jxl(rgb, w, h, bits, 1.f, lossless, 3, icc, iccn, exif, sizeof(exif), &n);
  assert(data && n && iccn && (!lossless || n > (1u << 20)));
  JxlDecoder *d = JxlDecoderCreate(NULL);
  const JxlPixelFormat format = {3, bits == 16 ? JXL_TYPE_UINT16 : JXL_TYPE_UINT8, JXL_NATIVE_ENDIAN, 0};
  assert(d);
  assert(JxlDecoderSubscribeEvents(d, JXL_DEC_BASIC_INFO | JXL_DEC_COLOR_ENCODING | JXL_DEC_FULL_IMAGE) == JXL_DEC_SUCCESS);
  assert(JxlDecoderSetInput(d, data, n) == JXL_DEC_SUCCESS);
  JxlDecoderCloseInput(d);
  assert(JxlDecoderProcessInput(d) == JXL_DEC_BASIC_INFO);
  JxlBasicInfo info;
  assert(JxlDecoderGetBasicInfo(d, &info) == JXL_DEC_SUCCESS);
  assert((int)info.xsize == w && (int)info.ysize == h && (int)info.bits_per_sample == bits);
  assert(JxlDecoderProcessInput(d) == JXL_DEC_COLOR_ENCODING);
  size_t len = 0;
  assert(JxlDecoderGetICCProfileSize(d, JXL_COLOR_PROFILE_TARGET_ORIGINAL, &len) == JXL_DEC_SUCCESS);
  assert(len == iccn && JxlDecoderGetColorAsICCProfile(d, JXL_COLOR_PROFILE_TARGET_ORIGINAL, decoded, len) == JXL_DEC_SUCCESS);
  assert(!memcmp(decoded, icc, len));
  assert(JxlDecoderProcessInput(d) == JXL_DEC_NEED_IMAGE_OUT_BUFFER);
  assert(JxlDecoderSetImageOutBuffer(d, &format, back, bytes) == JXL_DEC_SUCCESS);
  assert(JxlDecoderProcessInput(d) == JXL_DEC_FULL_IMAGE);
  assert(JxlDecoderProcessInput(d) == JXL_DEC_SUCCESS);
  if (lossless) assert(!memcmp(rgb, back, bytes));
  JxlDecoderDestroy(d);
  free(rgb); free(back); free(data);
  printf("PASS JPEG XL %d-bit %s, dimensions and ICC profile\n", bits, lossless ? "lossless exact pixels" : "lossy");
}

int main(void) {
  size_t n = 99;
  uint8_t rgb[3] = {0};
  assert(!nr_jxl(rgb, 1, 1, 12, 1.f, 0, 3, NULL, 0, NULL, 0, &n) && !n);
  assert(!nr_jxl(rgb, 1, 1, 8, NAN, 0, 3, NULL, 0, NULL, 0, &n) && !n);
  assert(!nr_jxl(rgb, 1, 1, 8, 1.f, 1, 3, NULL, 0, rgb, SIZE_MAX, &n) && !n);
  for (int bits = 8; bits <= 16; bits += 8) {
    check(bits, 0);
    check(bits, 1);
  }
  return 0;
}
