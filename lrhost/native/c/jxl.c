// JPEG XL, by its reference encoder.
#include "native.h"
#include <jxl/encode.h>
#include <jxl/resizable_parallel_runner.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

uint8_t *nr_jxl(const void *px, int w, int h, int bits, float distance, int lossless, int effort,
                const uint8_t *icc, size_t iccn, const uint8_t *exif, size_t exifn, size_t *n) {
  if (!n) return NULL;
  *n = 0;
  if (!px || w <= 0 || h <= 0 || (bits != 8 && bits != 16) ||
      (!lossless && (!isfinite(distance) || distance < 0)) ||
      (iccn && !icc) || (exifn && !exif) || exifn > SIZE_MAX - 4 ||
      (size_t)w > SIZE_MAX / h / 3 / (bits / 8)) return NULL;
  const size_t bytes = (size_t)w * h * 3 * (bits / 8);
  JxlEncoder *e = JxlEncoderCreate(NULL);
  if (!e) return NULL;
  void *run = JxlResizableParallelRunnerCreate(NULL);
  uint8_t *out = NULL;
  if (!run) goto end;
  JxlResizableParallelRunnerSetThreads(run, nr_cores > 0 ? nr_cores : 4);
  if (JxlEncoderSetParallelRunner(e, JxlResizableParallelRunner, run)) goto end;
  if (exifn && JxlEncoderUseBoxes(e)) goto end;
  if (bits > 8 && lossless && JxlEncoderSetCodestreamLevel(e, 10)) goto end;

  JxlBasicInfo b;
  JxlEncoderInitBasicInfo(&b);
  b.xsize = w; b.ysize = h; b.bits_per_sample = bits;
  b.num_color_channels = 3; b.uses_original_profile = lossless;
  if (JxlEncoderSetBasicInfo(e, &b)) goto end;
  if (iccn) {
    if (JxlEncoderSetICCProfile(e, icc, iccn)) goto end;
  } else {
    JxlColorEncoding c;
    JxlColorEncodingSetToSRGB(&c, 0);
    if (JxlEncoderSetColorEncoding(e, &c)) goto end;
  }

  // Never report a successful lossless export if the codec rejected the setting.
  JxlEncoderFrameSettings *f = JxlEncoderFrameSettingsCreate(e, NULL);
  if (!f || JxlEncoderFrameSettingsSetOption(f, JXL_ENC_FRAME_SETTING_EFFORT, effort)) goto end;
  if (lossless ? JxlEncoderSetFrameLossless(f, 1) : JxlEncoderSetFrameDistance(f, distance)) goto end;
  if (exifn) {
    uint8_t *x = calloc(1, exifn + 4);
    if (!x) goto end;
    memcpy(x + 4, exif, exifn);
    JxlEncoderStatus status = JxlEncoderAddBox(e, "Exif", x, exifn + 4, 0);
    free(x);
    if (status) goto end;
    JxlEncoderCloseBoxes(e);
  }
  JxlPixelFormat p = {3, bits == 16 ? JXL_TYPE_UINT16 : JXL_TYPE_UINT8, JXL_NATIVE_ENDIAN, 0};
  if (JxlEncoderAddImageFrame(f, &p, px, bytes)) goto end;
  JxlEncoderCloseInput(e);

  size_t cap = 1 << 20, at = 0;
  out = malloc(cap);
  while (out) {
    uint8_t *q = out + at;
    size_t left = cap - at;
    JxlEncoderStatus status = JxlEncoderProcessOutput(e, &q, &left);
    at = cap - left;
    if (status == JXL_ENC_SUCCESS) { *n = at; break; }
    if (status != JXL_ENC_NEED_MORE_OUTPUT || cap > SIZE_MAX / 2) break;
    uint8_t *z = realloc(out, cap * 2);
    if (!z) break;
    out = z; cap *= 2;
  }
end:
  JxlEncoderDestroy(e);
  if (run) JxlResizableParallelRunnerDestroy(run);
  if (!*n) { free(out); return NULL; }
  return out;
}
