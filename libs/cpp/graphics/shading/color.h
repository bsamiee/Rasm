#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

// --- [TYPES] ---------------------------------------------------------------------------

enum class Alpha_association : uint {
    coverage,
    stored,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant float3 color_rec709_luma = float3(0.2126F, 0.7152F, 0.0722F);

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename T>
static inline auto rec709_luma(const metal::vec<T, 3> rgb) -> T {
    return metal::dot(rgb, metal::vec<T, 3>(color_rec709_luma));
}

template <typename T>
static inline auto premultiply(const metal::vec<T, 4> straight, const T coverage) -> metal::vec<T, 4> {
    const T alpha = straight.a * coverage;
    return metal::vec<T, 4>(straight.rgb * alpha, alpha);
}

template <typename T>
static inline auto premultiply(const metal::vec<T, 4> straight, const Alpha_association mode = Alpha_association::coverage) -> metal::vec<T, 4> {
    return mode == Alpha_association::stored && !(straight.a > T(0) && straight.a < T(1)) ? straight : premultiply(straight, T(1));
}

template <typename T>
static inline auto unpremultiply(const metal::vec<T, 4> color, const Alpha_association mode = Alpha_association::coverage) -> metal::vec<T, 4> {
    const bool stored = mode == Alpha_association::stored;
    return stored && !(color.a > T(0) && color.a < T(1)) ? color : color.a > T(0) ? metal::vec<T, 4>(color.rgb / color.a, color.a) : metal::vec<T, 4>(T(0));
}

template <typename T, int N>
static inline auto premul_screen(const metal::vec<T, N> backdrop, const metal::vec<T, N> source) -> metal::vec<T, N> {
    return metal::fma(metal::vec<T, N>(T(1)) - backdrop, source, backdrop);
}

static inline auto ign_dither(const float2 pixel) -> float { return metal::fract(52.9829189F * metal::fract(metal::dot(pixel, float2(0.06711056F, 0.00583715F)))); }

static inline auto dither_8bit_offset(const float2 pixel) -> half { return half((ign_dither(pixel) + ign_dither(pixel + float2(17.0F, 59.0F)) - 1.0F) * (0.5F / 255.0F)); }

#endif
