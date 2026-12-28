#pragma once

#include <cstdint>
#include <memory>
#include <new>
#include <tiffio.h>
#include <unistd.h>

namespace tiff_export {
// Use a duplicate of the caller's empty, seekable file. libtiff owns the
// duplicate. Keep one mutable row for the LZW predictor, not a second image.
template<class Metadata, class ReadRow>
bool write_rgb(int fd, int w, int h, int bits, bool lzw, Metadata metadata, ReadRow read_row) {
    if (fd < 0 || w <= 0 || h <= 0 || (bits != 8 && bits != 16) ||
        w > INT32_MAX / h / 3 / (bits / 8)) return false;
    const int stride = w * 3 * (bits / 8);
    std::unique_ptr<uint8_t[]> row(new (std::nothrow) uint8_t[stride]);
    if (!row) return false;
    int copy = dup(fd);
    if (copy < 0) return false;
    std::unique_ptr<TIFF, decltype(&TIFFClose)> owner(TIFFFdOpen(copy, "Negatives", "w"), TIFFClose);
    TIFF *tif = owner.get();
    if (!tif) { close(copy); return false; }
    if (!TIFFSetField(tif, TIFFTAG_IMAGEWIDTH, w) ||
        !TIFFSetField(tif, TIFFTAG_IMAGELENGTH, h) ||
        !TIFFSetField(tif, TIFFTAG_SAMPLESPERPIXEL, 3) ||
        !TIFFSetField(tif, TIFFTAG_BITSPERSAMPLE, bits) ||
        !TIFFSetField(tif, TIFFTAG_ORIENTATION, ORIENTATION_TOPLEFT) ||
        !TIFFSetField(tif, TIFFTAG_PLANARCONFIG, PLANARCONFIG_CONTIG) ||
        !TIFFSetField(tif, TIFFTAG_PHOTOMETRIC, PHOTOMETRIC_RGB) ||
        !TIFFSetField(tif, TIFFTAG_COMPRESSION, lzw ? COMPRESSION_LZW : COMPRESSION_NONE) ||
        (lzw && !TIFFSetField(tif, TIFFTAG_PREDICTOR, PREDICTOR_HORIZONTAL)) ||
        !TIFFSetField(tif, TIFFTAG_ROWSPERSTRIP, TIFFDefaultStripSize(tif, stride)) ||
        !TIFFSetField(tif, TIFFTAG_SOFTWARE, "Negatives Android") || !metadata(tif)) return false;
    for (int y = 0; y < h; ++y) {
        if (!read_row(y * stride, stride, row.get()) ||
            TIFFWriteScanline(tif, row.get(), static_cast<uint32_t>(y), 0) != 1) return false;
    }
    return TIFFWriteDirectory(tif) == 1 && TIFFFlush(tif) == 1;
}
}
