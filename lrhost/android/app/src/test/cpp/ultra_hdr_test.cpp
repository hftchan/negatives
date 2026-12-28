// Pure native code, runnable on the build host without a phone or JNI.
#include "../../main/cpp/ultra_hdr.h"
#include <cassert>
#include <cmath>
#include <cstdio>
#include <vector>

int main() {
    constexpr size_t n = 65536;
    std::vector<uint16_t> pixels(3 * n);
    for (size_t i = 0; i < n; ++i) {
        pixels[3*i] = i;
        pixels[3*i+1] = n - 1 - i;
        pixels[3*i+2] = 65535;
    }
    auto *sdr = ultra_hdr::compact_sdr(pixels.data(), n);
    for (size_t i = 0; i < n; ++i) {
        int expected = std::lround(i * 255.0 / 65535.0);
        assert(sdr[4*i] == expected && sdr[4*i+1] == 255 - expected);
        assert(sdr[4*i+2] == 255 && sdr[4*i+3] == 255);
    }
    for (int w = 1; w <= 19; ++w) for (int h = 1; h <= 19; ++h) {
        const int cols = ultra_hdr::half(w), rows = ultra_hdr::half(h);
        assert(cols == (w+1)/2 && rows == (h+1)/2);
        std::vector<uint16_t> rgb(w * h * 3);
        // Only the final block is white, even if it holds just one sample.
        for (int y = 2*(rows-1); y < h; ++y) for (int x = 2*(cols-1); x < w; ++x) {
            for (int c = 0; c < 3; ++c) rgb[(y*w+x)*3+c] = 65535;
        }
        std::vector<uint8_t> result(cols * rows, 42);
        ultra_hdr::GainMap map{rgb.data(), w, h, result.data()};
        for (int y = rows - 1; y >= 0; --y) ultra_hdr::gain_row(&map, y, 0);
        for (size_t i = 0; i < result.size(); ++i) assert(result[i] == (i+1 == result.size() ? 255 : 0));
    }
    puts("PASS Ultra HDR: all 65536 input levels and 361 crop sizes");
}
