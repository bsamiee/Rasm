#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) shader_texture_channel : uint32_t {
    shader_texture_channel_red = 0U,
    shader_texture_channel_green = 1U,
    shader_texture_channel_blue = 2U,
    shader_texture_channel_alpha = 3U
} shader_texture_channel;

typedef enum __attribute__((enum_extensibility(closed))) shader_coverage_kind : uint32_t {
    shader_coverage_kind_constant = 0U,
    shader_coverage_kind_linear = 1U,
    shader_coverage_kind_rounded = 2U,
    shader_coverage_kind_clouds = 3U,
    shader_coverage_kind_clusters = 4U,
    shader_coverage_kind_light = 5U,
    shader_coverage_kind_stretched = 6U,
    shader_coverage_kind_contained = 7U,
    shader_coverage_kind_covering = 8U,
    shader_coverage_kind_focal = 9U
} shader_coverage_kind;

typedef struct shader_effect_frame {
    float pixel;
    shading_color_encoding encoding;
    int32_t size;
} shader_effect_frame;

typedef struct shader_coverage {
    simd_float4 shape;
    shader_coverage_kind kind;
    uint32_t inverted;
    float radius;
    float feather;
    uint32_t seed;
} shader_coverage;

typedef struct shader_varying {
    shader_coverage coverage;
    float value;
    float least;
} shader_varying;

typedef struct shader_scatter {
    shader_coverage density;
    shader_coverage size;
    shader_coverage gain;
    shader_coverage attractor;
    metal_scatter_parameters elements;
} shader_scatter;

typedef struct shader_limit {
    shader_coverage coverage;
    float mix;
    Blending_parameters blending;
    float least MEANING("Share of the effect that stays where the coverage ends");
} shader_limit;

typedef struct shader_luma_sampling {
    simd_uint2 grid;
    metal_pixel_encoding pixels;
} shader_luma_sampling;

typedef struct shader_luma_reduce_result {
#ifdef __METAL_VERSION__
    metal::atomic_float sum_luma;
    metal::atomic_float sum_weight;
#else
    float sum_luma;
    float sum_weight;
#endif
} shader_luma_reduce_result;

typedef struct shader_blur_raster {
    simd_float4 extent;
    shader_coverage_kind fit;
    shader_texture_channel channel;
    float feather;
} shader_blur_raster;

static_assert(sizeof(shader_blur_raster) == 32U && alignof(shader_blur_raster) == 16U);
static_assert(sizeof(shader_effect_frame) == 12U && alignof(shader_effect_frame) == 4U);
static_assert(sizeof(shader_coverage) == 48U && alignof(shader_coverage) == 16U);
static_assert(sizeof(shader_varying) == 64U && alignof(shader_varying) == 16U);
static_assert(sizeof(shader_scatter) == 496U && alignof(shader_scatter) == 16U);
static_assert(sizeof(shader_limit) == 96U && alignof(shader_limit) == 16U);
static_assert(sizeof(shader_luma_sampling) == 16U && alignof(shader_luma_sampling) == 8U);
static_assert(sizeof(shader_luma_reduce_result) == 8U && alignof(shader_luma_reduce_result) == 4U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
template <typename T>
static inline auto interval_coverage(const T local, const T extent, const T footprint) -> T {
    const T reciprocal = T(1.0F) / metal::max(footprint, T(FLT_MIN));
    return metal::clamp(T(0.5F) + metal::min(local, extent - local) * reciprocal, T(0.0F), metal::saturate(extent * reciprocal));
}

static inline auto box_coverage(const float2 point, const float4 bounds, const float2 footprint) -> float {
    const float2 overlap = interval_coverage(point - bounds.xy, bounds.zw, footprint);
    return overlap.x * overlap.y;
}

static inline auto light_coverage(const shader_coverage field, const float4 color) -> float {
    const float level = srgb_encoded(float3(luminance(color))).x;
    const float2 inside = metal::saturate(1.0F + float2(level - field.shape.x, field.shape.y - level) / metal::max(field.feather, 1e-4F));
    const float2 eased = inside * inside * (3.0F - 2.0F * inside);
    return eased.x * eased.y;
}

static inline auto coverage_falloff(const float coverage, const float power) -> float {
    return coverage <= 0.0F ? 0.0F : coverage >= 1.0F ? 1.0F : power == 1.0F ? coverage : metal::fast::powr(coverage, power);
}
#endif
