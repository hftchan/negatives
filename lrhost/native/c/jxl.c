// JPEG XL, by its reference encoder.
#include "native.h"
#include <jxl/encode.h>
#include <jxl/resizable_parallel_runner.h>
#include <stdlib.h>
#include <string.h>
uint8_t *nr_jxl(const void *px, int w, int h, int bits, float distance, int lossless, int effort, const uint8_t *icc, size_t iccn, const uint8_t *exif, size_t exifn, size_t *n) {
  JxlEncoder *e = JxlEncoderCreate(0); void *run = JxlResizableParallelRunnerCreate(0); JxlResizableParallelRunnerSetThreads(run, nr_cores > 0 ? nr_cores : 4); uint8_t *out = 0; size_t cap = 1 << 20, at = 0; int ok = 0; *n = 0;
  JxlEncoderSetParallelRunner(e, JxlResizableParallelRunner, run); if (exifn) JxlEncoderUseBoxes(e); if (bits > 8 && lossless) JxlEncoderSetCodestreamLevel(e, 10);
  JxlBasicInfo b; JxlEncoderInitBasicInfo(&b); b.xsize = w; b.ysize = h; b.bits_per_sample = bits; b.num_color_channels = 3; b.uses_original_profile = lossless; if (JxlEncoderSetBasicInfo(e, &b)) goto end;
  if (icc && iccn) { if (JxlEncoderSetICCProfile(e, icc, iccn)) goto end; } else { JxlColorEncoding c; JxlColorEncodingSetToSRGB(&c, 0); if (JxlEncoderSetColorEncoding(e, &c)) goto end; }
  JxlEncoderFrameSettings *f = JxlEncoderFrameSettingsCreate(e, 0); JxlEncoderFrameSettingsSetOption(f, JXL_ENC_FRAME_SETTING_EFFORT, effort); if (lossless) JxlEncoderSetFrameLossless(f, 1); else JxlEncoderSetFrameDistance(f, distance);
  if (exifn) { uint8_t *x = calloc(1, exifn + 4); memcpy(x + 4, exif, exifn); JxlEncoderAddBox(e, "Exif", x, exifn + 4, 0); free(x); JxlEncoderCloseBoxes(e); }
  JxlPixelFormat p = {3, bits > 8 ? JXL_TYPE_UINT16 : JXL_TYPE_UINT8, JXL_NATIVE_ENDIAN, 0}; if (JxlEncoderAddImageFrame(f, &p, px, (size_t)w * h * 3 * (bits > 8 ? 2 : 1))) goto end; JxlEncoderCloseInput(e);
  out = malloc(cap); for (;;) { uint8_t *q = out + at; size_t left = cap - at; JxlEncoderStatus s = JxlEncoderProcessOutput(e, &q, &left); at = q - out; if (s == JXL_ENC_SUCCESS) { ok = 1; break; } if (s != JXL_ENC_NEED_MORE_OUTPUT) break; uint8_t *z = realloc(out, cap *= 2); if (!z) break; out = z; }
end: JxlEncoderDestroy(e); JxlResizableParallelRunnerDestroy(run); if (!ok) { free(out); return 0; } *n = at; return out; }
