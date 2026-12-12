#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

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
    return metal::dot(rgb, metal::vec<T, 3>(float3(0.2126F, 0.7152F, 0.0722F)));
}

static inline auto soft_knee(const float level, const float threshold, const float knee) -> float {
    const float rise = metal::max(knee - metal::abs(level - threshold), 0.0F);
    return metal::max(level - threshold, 0.0F) + (knee > 0.0F ? 0.25F * rise * (rise / knee) : 0.0F);
}

// --- [TRANSFER]

static inline auto power_curve_with_toe(const float3 magnitude, const float3 power, const float3 offset, const bool forward) -> float3 {
    const float3 spread = 1.0F + offset;
    const float3 knee = offset / (power - 1.0F);
    const float3 slope = metal::powr(knee * power / spread, power) / knee;
    const bool3 has_toe = offset > 0.0F;
    const bool3 upper = has_toe && magnitude >= (forward ? knee : knee * slope);
    const float3 sample = metal::select(metal::max(magnitude, 0.0F), forward ? (magnitude + offset) / spread : magnitude, upper);
    const float3 raised = metal::powr(sample, forward ? power : 1.0F / power);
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
    const uint reversed = metal::reverse_bits(metal::interleave(ushort(pixel.x ^ pixel.y), ushort(pixel.y)));
    return depth == 0U ? 0.5F : metal::ldexp(float(reversed >> (32U - 2U * depth)) + 0.5F, -2 * int(depth));
}

#endif
