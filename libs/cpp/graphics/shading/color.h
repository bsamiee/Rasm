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

static inline auto translucency(const float alpha) -> float { return alpha > 0.0F && alpha < 1.0F ? alpha : 1.0F; }

static inline auto premultiply_translucent(const float4 straight) -> float4 { return float4(straight.rgb * translucency(straight.a), straight.a); }

static inline auto unpremultiply_translucent(const float4 color) -> float4 { return float4(color.rgb / translucency(color.a), color.a); }

// --- [LEVELS]

template <typename T>
static inline auto rec709_luma(const metal::vec<T, 3> rgb) -> T {
    return metal::dot(rgb, metal::vec<T, 3>(float3(0.2126F, 0.7152F, 0.0722F)));
}

static inline auto soft_knee(const float level, const float threshold, const float knee) -> float {
    const float rise = metal::max(knee - metal::abs(level - threshold), 0.0F);
    return metal::max(level - threshold, 0.0F) + metal::select(0.0F, 0.25F * rise * (rise / knee), knee > 0.0F);
}

// --- [DITHER]

static inline auto ign_dither(const float2 pixel) -> float { return metal::fract(52.9829189F * metal::fract(metal::dot(pixel, float2(0.06711056F, 0.00583715F)))); }

static inline auto dithered(const half4 color, const float2 pixel) -> half4 {
    const half offset = half((ign_dither(pixel) + ign_dither(pixel + float2(17.0F, 59.0F)) - 1.0F) * (0.5F / 255.0F));
    return half4(metal::clamp(color.rgb + offset * color.a, 0.0H, metal::max(color.rgb, color.a)), color.a);
}

#endif
