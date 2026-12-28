#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>

namespace ultra_hdr {
// Map both endpoints exactly. Rounding a right shift by eight instead
// wraps codes 65408...65535 to zero when narrowed to a byte.
constexpr uint8_t to_sdr(uint16_t value) {
    return static_cast<uint8_t>((value + 128u) / 257u);
}

inline int half(int size) { return size / 2 + size % 2; }

struct GainMap {
    const uint16_t *rgb;
    int width, height;
    uint8_t *gain;
};

inline float highlight(const uint16_t *rgb) {
    const float r = rgb[0] / 65535.f, g = rgb[1] / 65535.f, b = rgb[2] / 65535.f;
    const float luma = 0.2126f * r + 0.7152f * g + 0.0722f * b;
    return std::max(luma, std::max(r, std::max(g, b)) * 0.85f);
}

// Keep the last row and column of odd crops. Extend the edge of each
// incomplete 2x2 block just as for a one-pixel crop.
inline void gain_row(void *context, int y, int) {
    const auto &m = *static_cast<const GainMap *>(context);
    const int width = half(m.width);
    const auto *top = m.rgb + static_cast<size_t>(2 * y) * m.width * 3;
    const auto *bottom = 2 * y + 1 < m.height ? top + 3 * m.width : top;
    for (int x = 0; x < width; ++x) {
        const int a = 6 * x, b = 2 * x + 1 < m.width ? a + 3 : a;
        const float l = (highlight(top + a) + highlight(top + b) +
                         highlight(bottom + a) + highlight(bottom + b)) * 0.25f;
        const float t = std::clamp((l - 0.62f) / 0.38f, 0.f, 1.f);
        const float gain = t * t * (3.f - 2.f * t);
        m.gain[static_cast<size_t>(y) * width + x] = static_cast<uint8_t>(gain * 255.f + 0.5f);
    }
}

// Once the gain map is finished, compact six bytes of RGB16 to four
// bytes of RGBA8 in the same allocation. Each load precedes its stores.
inline uint8_t *compact_sdr(uint16_t *rgb, size_t pixels) {
    auto *dst = reinterpret_cast<uint8_t *>(rgb);
    for (size_t i = 0; i < pixels; ++i) {
        const uint8_t r = to_sdr(rgb[3*i]), g = to_sdr(rgb[3*i+1]), b = to_sdr(rgb[3*i+2]);
        dst[4*i] = r;
        dst[4*i+1] = g;
        dst[4*i+2] = b;
        dst[4*i+3] = 255;
    }
    return dst;
}
}
