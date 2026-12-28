#include "../../main/cpp/tiff_export.h"
#include <cassert>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <vector>

int main() {
    constexpr int w = 779, h = 159;
    auto meta = [](TIFF *t) { return TIFFSetField(t, TIFFTAG_MODEL, "Test camera"); };
    for (int bits : {8, 16}) for (bool lzw : {false, true}) {
        const int stride = w * 3 * bits / 8;
        std::vector<uint8_t> data(stride * h), row(stride);
        for (size_t i = 0; i < data.size(); ++i) data[i] = (i * 19 + i / 257) % 256;
        auto read = [&](int offset, int n, uint8_t *dst) {
            memcpy(dst, data.data() + offset, n);
            return true;
        };
        FILE *f = tmpfile();
        assert(f);
        assert(tiff_export::write_rgb(fileno(f), w, h, bits, lzw, meta, read));
        assert(lseek(fileno(f), 0, SEEK_SET) == 0);
        TIFF *t = TIFFFdOpen(dup(fileno(f)), "test", "r");
        assert(t);
        uint16_t depth = 0, compression = 0;
        char *model = nullptr;
        assert(TIFFGetField(t, TIFFTAG_MODEL, &model) && !strcmp(model, "Test camera"));
        assert(TIFFGetField(t, TIFFTAG_BITSPERSAMPLE, &depth) && depth == bits);
        assert(TIFFGetField(t, TIFFTAG_COMPRESSION, &compression) &&
               compression == (lzw ? COMPRESSION_LZW : COMPRESSION_NONE));
        for (int y = 0; y < h; ++y) {
            assert(TIFFReadScanline(t, row.data(), y, 0) == 1);
            assert(!memcmp(row.data(), data.data() + y * stride, stride));
        }
        TIFFClose(t);
        fclose(f);
    }
    FILE *f = tmpfile();
    assert(f);
    auto interrupted = [](int offset, int n, uint8_t *dst) {
        memset(dst, 0, n);
        return offset < n * 4;
    };
    assert(!tiff_export::write_rgb(fileno(f), w, h, 16, true, meta, interrupted));
    fclose(f);
    int full = open("/dev/full", O_WRONLY);
    assert(full >= 0);
    TIFFErrorHandler old = TIFFSetErrorHandler(nullptr);
    assert(!tiff_export::write_rgb(full, w, h, 16, false, meta, [](int, int, uint8_t *) { return true; }));
    TIFFSetErrorHandler(old);
    close(full);
    puts("PASS TIFF 8/16-bit RGB, plain/LZW exact pixels, interrupted source and full disk");
}
