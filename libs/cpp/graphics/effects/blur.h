#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../shading/aperture.h"
#include "../shading/color.h"
#include "coverage.h"

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

enum { shader_diffraction_tile_size = 256, shader_diffraction_samples_per_lane = 16, shader_diffraction_lines_per_group = 512 / shader_diffraction_tile_size };

typedef enum shader_blur_edge : uint32_t { shader_blur_edge_transparent = 0U, shader_blur_edge_clamp = 1U, shader_blur_edge_normalize = 2U } shader_blur_edge;

typedef enum shader_smear : uint32_t { shader_smear_straight = 0U, shader_smear_zoom = 1U, shader_smear_spin = 2U } shader_smear;

// --- [MODELS] --------------------------------------------------------------------------

// --- [BLURS]

typedef struct shader_gaussian_blur {
    simd_float2 direction;
    float radius;
    float sigma;
    float taps;
    shader_blur_edge edge;
} shader_gaussian_blur;

typedef struct shader_kawase_blur {
    float radius;
    float stages;
    uint32_t karis;
    shader_blur_edge edge;
} shader_kawase_blur;

typedef struct shader_field_blur {
    shader_varying radius;
    float taps;
    shader_blur_edge edge;
} shader_field_blur;

typedef struct shader_backdrop_blur {
    float radius;
    float saturation;
    float brightness;
    float falloff;
    float taps;
} shader_backdrop_blur;

typedef struct shader_directional_blur {
    simd_float2 center;
    float radius;
    float angle;
    float taper;
    shader_smear smear;
    float taps;
    shader_blur_edge edge;
} shader_directional_blur;

typedef struct shader_spectral_blur {
    simd_float2 axis;
    float taps;
    shader_blur_edge edge;
} shader_spectral_blur;

// --- [OPTICS]

typedef struct shader_bokeh_blur {
    shader_varying radius;
    metal_iris_parameters iris;
    float fringe;
    float highlights;
    float taps;
    float cat_eye;
    float swirl;
} shader_bokeh_blur;

typedef struct shader_motion_blur {
    simd_float2 velocity;
    float shutter;
    float taper;
    float taps;
} shader_motion_blur;

typedef struct shader_kuwahara {
    shader_varying radius;
    float sharpness;
    float eccentricity;
} shader_kuwahara;

typedef struct shader_bilateral {
    float sigma;
    float step;
} shader_bilateral;

typedef struct shader_diffraction {
    uint32_t rays;
    uint32_t taps;
    float threshold;
} shader_diffraction;

typedef struct shader_diffraction_tile {
    uint32_t first;
    uint32_t support;
    float threshold;
    float intensity;
} shader_diffraction_tile;

typedef struct shader_chromatic_fringe {
    simd_float2 axis;
    float separation;
    float order;
    float taps;
} shader_chromatic_fringe;

// --- [SURFACES]

typedef struct shader_blur_stage {
    float radius;
    uint32_t karis;
} shader_blur_stage;

typedef struct shader_blur_import {
    simd_uint2 origin;
    metal_display_encoding encoding;
} shader_blur_import;

typedef struct shader_blur_raster {
    simd_float4 extent;
    shader_coverage_kind fit;
    shader_texture_channel channel;
    float feather;
} shader_blur_raster;

typedef struct shader_surface_blur {
    shader_blur_raster radius_field;
    shader_blur_raster application_mask;
    simd_float4 tint;
    simd_float2 extent;
    simd_uint2 origin;
    uint32_t aligned;
    int32_t size;
    float pixel_length;
    float max_lod;
    shader_blur_edge edge;
    metal_display_encoding source_encoding;
    metal_display_encoding destination_encoding;
} shader_surface_blur;

static_assert(sizeof(shader_gaussian_blur) == 24U && alignof(shader_gaussian_blur) == 8U);
static_assert(sizeof(shader_kawase_blur) == 16U && alignof(shader_kawase_blur) == 4U);
static_assert(sizeof(shader_field_blur) == 80U && alignof(shader_field_blur) == 16U);
static_assert(sizeof(shader_backdrop_blur) == 20U && alignof(shader_backdrop_blur) == 4U);
static_assert(sizeof(shader_directional_blur) == 32U && alignof(shader_directional_blur) == 8U);
static_assert(sizeof(shader_spectral_blur) == 16U && alignof(shader_spectral_blur) == 8U);
static_assert(sizeof(shader_bokeh_blur) == 112U && alignof(shader_bokeh_blur) == 16U);
static_assert(sizeof(shader_motion_blur) == 24U && alignof(shader_motion_blur) == 8U);
static_assert(sizeof(shader_kuwahara) == 80U && alignof(shader_kuwahara) == 16U);
static_assert(sizeof(shader_bilateral) == 8U && alignof(shader_bilateral) == 4U);
static_assert(sizeof(shader_diffraction) == 12U && alignof(shader_diffraction) == 4U);
static_assert(sizeof(shader_chromatic_fringe) == 24U && alignof(shader_chromatic_fringe) == 8U);
static_assert(sizeof(shader_blur_stage) == 8U && alignof(shader_blur_stage) == 4U);
static_assert(sizeof(shader_blur_import) == 16U && alignof(shader_blur_import) == 8U);
static_assert(sizeof(shader_blur_raster) == 32U && alignof(shader_blur_raster) == 16U);
static_assert(sizeof(shader_surface_blur) == 128U && alignof(shader_surface_blur) == 16U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__
#include "../shading/filter.h"
#include "../shading/hash.h"
#include "../shading/optics.h"
#include "../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Blur_footprint {
    float2 position;
    float radius;
    float taps;
    float sigma;
};

struct Blur_domain {
    float4 bounds;
    float2 texel;
    shader_blur_edge edge;
};

struct Blur_axis {
    float2 direction;
    float texel;
    float stride;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto dithered_bearing(const float2 position) -> float2 {
    const float turn = 2.0F * ign_dither(position);
    return float2(metal::fast::cospi(turn), metal::fast::sinpi(turn));
}

template <typename Sample>
static inline auto blur_taps(const Sample sample, const Blur_domain domain) {
    return [=](const float2 point, const float weight) __attribute__((always_inline)) {
        const float shown = domain.edge == shader_blur_edge_clamp ? weight : weight * box_coverage(point, domain.bounds, domain.texel);
        return metal::float2x4(shown > 0.0F ? float4(sample(point)) * shown : float4(0.0F), float4(domain.edge == shader_blur_edge_normalize ? shown : weight));
    };
}

static inline auto disc_texels(const float radius, const float texel) -> float {
    const float side = 2.0F * metal::ceil(radius / texel) + 1.0F;
    return side * side;
}

template <typename Tap>
[[gnu::always_inline]] static inline auto blur_spiral(const Tap tap, const Blur_footprint footprint, const float texel) -> float4 {
    const float count = footprint_taps(disc_texels(footprint.radius, texel), footprint.taps);
    const auto center = tap(footprint.position, 1.0F);
    const auto gathered = [&] {
        return radial_sum(center, footprint.radius * dithered_bearing(footprint.position), math_golden_angle, count - 1.0F, [&](const float2 spoke, const float index) {
            const float area = (index + 1.5F) / count;
            return tap(footprint.position + spoke * metal::fast::sqrt(area), gaussian_weight(area, footprint.sigma));
        });
    };
    return blur_average(footprint.radius > 0.0F && count > 1.0F ? gathered() : center);
}

template <typename Tap>
[[gnu::always_inline]] static inline auto blur_gaussian(const Tap tap, const Blur_footprint footprint, const Blur_axis axis) -> float4 {
    const float stride = metal::max(1.0F, metal::floor(axis.stride));
    const float count = footprint_taps(footprint.radius / axis.texel, footprint.taps * stride);
    const float spacing = footprint.radius / count;
    const float sigma = footprint.sigma / spacing;
    const auto center = tap(footprint.position, 1.0F);
    const auto gathered = [&](const uint tap_index, const metal::float2x4 sum) {
        const float index = float(tap_index);
        const float2 steps(index, metal::min(index + stride - 1.0F, count));
        const float2 weights = gaussian_weight(steps * steps, sigma) * float2(1.0F, steps.y - steps.x);
        const float weight = weights.x + weights.y;
        const float2 offset = axis.direction * (spacing * (index + weights.y / metal::max(weight, FLT_MIN)));
        return sum + tap(footprint.position + offset, weight) + tap(footprint.position - offset, weight);
    };
    return blur_average(footprint.radius > 0.0F ? fold(1U, uint(count) + 1U, uint(stride), center, gathered) : center);
}

template <typename Tap>
[[gnu::always_inline]] static inline auto blur_streak(const Tap tap, const float2 position, const float2 axis, const float pixel, const float taper, const float taps) -> float4 {
    const float count = footprint_taps(2.0F * metal::fast::length(axis) / metal::max(pixel, FLT_MIN), taps);
    const auto exposure = [&](const uint index, const metal::float2x4 sum) {
        const float time = (2.0F * float(index) + 1.0F) / count - 1.0F;
        return sum + tap(position + time * axis, 1.0F - metal::saturate(taper) * metal::abs(time));
    };
    return blur_average(count > 1.0F ? fold(0U, uint(count), 1U, metal::float2x4(0.0F), exposure) : tap(position, 1.0F));
}

static inline auto blur_direction(const shader_directional_blur blur, const float2 position, const float4 bounds) -> float2 {
    const float2 local = position - bounds.xy - blur.center * bounds.zw;
    const float2 zoom = local / metal::max3(metal::fast::length(local), metal::fast::length(bounds.zw) * 0.5F, 1.0F);
    const auto course = [&]() -> float2 {
        switch (blur.smear) {
        case shader_smear_straight:
            return bearing(blur.angle);
        case shader_smear_zoom:
            return zoom;
        case shader_smear_spin:
            return float2(-zoom.y, zoom.x);
        }
    };
    return blur.radius * course();
}

template <typename Tap>
[[gnu::always_inline]] static inline auto blur_spectral(const Tap tap, const float2 position, const float2 axis, const float pixel, const float taps) -> float4 {
    constexpr uint last_band = optical_band_count - 2U;
    constexpr float bands = float(last_band + 1U);
    const float steps = metal::ceil(metal::fast::length(axis) / (0.5F * bands * metal::max(pixel, FLT_MIN)));
    const float count = footprint_taps(bands * steps, taps);
    const float spacing = bands / count;
    const auto integrated = [&](const uint index, const metal::float2x4 sum) {
        const float lambda = (float(index) + 0.5F) * spacing;
        const uint band = metal::min(uint(lambda), last_band);
        const float3 weight = metal::mix(optical_bands[band].rgb, optical_bands[band + 1U].rgb, lambda - float(band));
        const metal::float2x4 sample = tap(position + axis * (2.0F * lambda / bands - 1.0F), 1.0F);
        const float4 spectral(weight, 1.0F);
        return metal::float2x4(metal::fma(sample[0], spectral, sum[0]), metal::fma(sample[1], spectral, sum[1]));
    };
    const float4 color = blur_average(metal::any(axis != 0.0F) ? fold(0U, uint(count), 1U, metal::float2x4(0.0F), integrated) : tap(position, 1.0F));
    return float4(color.rgb, metal::saturate(color.a));
}

static inline auto blur_tint(const float4 color, const shader_backdrop_blur backdrop, const float4 tint) -> float4 {
    const float3 saturated = backdrop.brightness * metal::mix(float3(rec709_luma(color.rgb)), color.rgb, backdrop.saturation);
    return float4(metal::mix(saturated, tint.rgb * color.a, tint.a), color.a);
}
#endif
