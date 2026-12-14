#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant float3 rec709_luma_weights(0.2126F, 0.7152F, 0.0722F);
constexpr constant metal::float3x3 srgb_to_display_p3(float3(0.82246197F, 0.03319420F, 0.01708263F), float3(0.17753803F, 0.96680580F, 0.07239744F), float3(0.0F, 0.0F, 0.91051993F));
constexpr constant metal::float3x3 display_p3_to_srgb(float3(1.22494018F, -0.04205695F, -0.01963755F), float3(-0.22494018F, 1.04205695F, -0.07863605F), float3(0.0F, 0.0F, 1.09827360F));

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ALPHA]

template <typename T>
static inline auto premultiply(const metal::vec<T, 4> straight, const T coverage = T(1)) -> metal::vec<T, 4> {
    const T alpha = straight.a * coverage;
    return metal::vec<T, 4>(straight.rgb * alpha, alpha);
}

template <typename T>
static inline auto unpremultiply(const metal::vec<T, 4> color) -> metal::vec<T, 4> {
    return color.a > T(0) ? metal::vec<T, 4>(color.rgb / color.a, color.a) : metal::vec<T, 4>(T(0));
}

template <typename T>
static inline auto translucency(const T alpha) -> T {
    return alpha > T(0) && alpha < T(1) ? alpha : T(1);
}

template <typename T>
static inline auto premultiply_translucent(const metal::vec<T, 4> straight) -> metal::vec<T, 4> {
    return metal::vec<T, 4>(straight.rgb * translucency(straight.a), straight.a);
}

template <typename T>
static inline auto unpremultiply_translucent(const metal::vec<T, 4> color) -> metal::vec<T, 4> {
    return metal::vec<T, 4>(color.rgb / translucency(color.a), color.a);
}

// --- [LEVELS]

template <typename T>
static inline auto rec709_luma(const metal::vec<T, 3> rgb) -> T {
    return metal::dot(rgb, metal::vec<T, 3>(rec709_luma_weights));
}

static inline auto soft_knee(const float level, const float threshold, const float knee) -> float {
    const float rise = metal::max(knee - metal::abs(level - threshold), 0.0F);
    return metal::max(level - threshold, 0.0F) + (knee > 0.0F ? 0.25F * rise * (rise / knee) : 0.0F);
}

// --- [TRANSFER]

static inline auto display_encoded(const float3 rgb, const uint encoding) -> float3 {
    const float3 linear = encoding == 1U || encoding == 2U ? srgb_to_display_p3 * rgb : rgb;
    const auto transfer = [&]() {
        const float3 magnitude = metal::abs(linear);
        return metal::sign(linear) * metal::select(12.92F * magnitude, 1.055F * metal::fast::powr(magnitude, float3(1.0F / 2.4F)) - 0.055F, magnitude > 0.0031308F);
    };
    return encoding >= 2U ? transfer() : linear;
}

static inline auto display_decoded(const float3 rgb, const uint encoding) -> float3 {
    const auto transfer = [&]() {
        const float3 magnitude = metal::abs(rgb);
        return metal::sign(rgb) * metal::select(magnitude / 12.92F, metal::fast::powr((magnitude + 0.055F) / 1.055F, float3(2.4F)), magnitude > 0.04045F);
    };
    const float3 linear = encoding >= 2U ? transfer() : rgb;
    return encoding == 1U || encoding == 2U ? display_p3_to_srgb * linear : linear;
}

static inline auto power_curve_with_toe(const float3 magnitude, const float3 power, const float3 offset, const bool forward) -> float3 {
    const float3 spread = 1.0F + offset;
    const float3 knee = offset / (power - 1.0F);
    const float3 slope = metal::fast::powr(knee * power / spread, power) / knee;
    const bool3 has_toe = offset > 0.0F;
    const bool3 upper = has_toe && magnitude >= (forward ? knee : knee * slope);
    const float3 sample = metal::select(metal::max(magnitude, 0.0F), forward ? (magnitude + offset) / spread : magnitude, upper);
    const float3 raised = metal::fast::powr(sample, forward ? power : 1.0F / power);
    return metal::select(forward ? raised : metal::select(raised, spread * raised - offset, upper), forward ? magnitude * slope : magnitude / slope, has_toe && !upper);
}

// --- [DITHER]

static inline auto ign_dither(const float2 pixel) -> float { return metal::fract(52.9829189F * metal::fract(metal::dot(pixel, float2(0.06711056F, 0.00583715F)))); }

static inline auto dither_8bit_offset(const float2 pixel) -> half { return half((ign_dither(pixel) + ign_dither(pixel + float2(17.0F, 59.0F)) - 1.0F) * (0.5F / 255.0F)); }

static inline auto dithered(const half4 color, const float2 pixel) -> half4 {
    return half4(metal::clamp(color.rgb + dither_8bit_offset(pixel) * color.a, 0.0H, metal::max(color.rgb, color.a)), color.a);
}

static inline auto bayer_threshold(const uint2 pixel, const uint levels = 2U) -> float {
    const uint depth = metal::min(levels, uint((FLT_MANT_DIG - 1) / 2));
    // SwiftUI stitcher cannot lower air.interleave.i32
    const auto spread = [](const uint2 lanes, const uint shift, const uint mask) { return (lanes | (lanes << shift)) & mask; };
    const uint2 words = uint2(pixel.x ^ pixel.y, pixel.y) & ((1U << depth) - 1U);
    const uint2 bytes = spread(words, 8U, 0x00FF00FFU);
    const uint2 nibbles = spread(bytes, 4U, 0x0F0F0F0FU);
    const uint2 pairs = spread(nibbles, 2U, 0x33333333U);
    const uint2 bits = spread(pairs, 1U, 0x55555555U);
    const uint reversed = metal::reverse_bits(bits.x | (bits.y << 1U));
    return depth == 0U ? 0.5F : metal::ldexp(float(reversed >> (32U - 2U * depth)) + 0.5F, -2 * int(depth));
}

#endif
