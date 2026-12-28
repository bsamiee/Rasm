#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#include "coverage.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_blur_most_taps = 256, shader_kuwahara_pairs = 12 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [FILTERS]

typedef struct shader_kuwahara {
    shader_varying radius;
    float sharpness;
    float eccentricity;
    float uniformity MEANING("Standard deviation of the structure tensor smoothing in points");
} shader_kuwahara;

static_assert(sizeof(shader_kuwahara) == 80U && alignof(shader_kuwahara) == 16U);

// --- [SURFACES]

typedef struct shader_blur_import {
    simd_uint2 origin;
    shading_color_encoding encoding;
} shader_blur_import;

typedef struct shader_blur_raster {
    simd_float4 extent;
    shader_coverage_kind fit;
    shader_texture_channel channel;
    float feather;
} shader_blur_raster;

static_assert(sizeof(shader_blur_import) == 16U && alignof(shader_blur_import) == 8U);
static_assert(sizeof(shader_blur_raster) == 32U && alignof(shader_blur_raster) == 16U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float level_deviation = 16.0F;

// --- [SAMPLING]

struct Blur_footprint {
    float2 position;
    float radius;
    float taps;
    float sigma;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto pixel_sequence(const float2 position, const float texel, const uint count = 1U, const uint frame = 0U) {
    return sample_sequence(as_type<uint2>(int2(metal::floor(position / texel))), frame, 0U, count);
}

static inline auto pixel_bearing(const float2 position, const float texel) -> float2 { return bearing(math_tau * pixel_sequence(position, texel)(0U).square.x); }

static inline auto disc_texels(const float radius, const float texel) -> float {
    const float side = 2.0F * metal::ceil(radius / texel) + 1.0F;
    return side * side;
}

static inline auto blur_budget(const float taps) -> float { return metal::min(taps, float(shader_blur_most_taps)); }

template <typename Tap>
[[gnu::always_inline]] static inline auto blur_disc(const Tap tap, const Blur_footprint footprint, const float texel, const uint frame = 0U) -> float4 {
    const uint count = uint(metal::max(1.0F, metal::min(disc_texels(footprint.radius, texel), metal::floor(blur_budget(footprint.taps)))));
    const auto sequence = pixel_sequence(footprint.position, texel, count, frame);
    const float sigma = metal::min(footprint.sigma, level_deviation);
    const float held = 1.0F - gaussian_weight(1.0F, sigma);
    const auto gathered = [&](const uint index, const metal::float2x4 sum) {
        const float2 across = sequence(index).disc();
        const float inside = metal::length_squared(across);
        const float squared = -2.0F * sigma * sigma * metal::log(metal::max(metal::fma(-inside, held, 1.0F), FLT_EPSILON));
        return sum + tap(footprint.position + footprint.radius * metal::sqrt(safe_div(squared, inside, 1.0F)) * across, 1.0F);
    };
    const metal::float2x4 sum = footprint.radius > 0.0F ? fold(Steps<shader_blur_most_taps>(count), metal::float2x4(0.0F), gathered) : tap(footprint.position, 1.0F);
    return safe_div(float4(sum[0]), float4(sum[1]));
}

#endif
