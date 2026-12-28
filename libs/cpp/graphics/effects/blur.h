#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#include "coverage.h"
#include "graphics/imaging/camera/lens.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_blur_most_taps = 256, shader_diffraction_most_rays = 64, shader_kuwahara_pairs = 12 };

PRESET float least_blur = 0.25F;

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) shader_blur_edge : uint32_t {
    shader_blur_edge_transparent = 0U,
    shader_blur_edge_clamp = 1U,
    shader_blur_edge_normalize = 2U
} shader_blur_edge;

// --- [BLURS]

typedef struct shader_bokeh_blur {
    shader_varying radius;
    Lens_pupil pupil;
    float highlights;
    float taps;
} shader_bokeh_blur;

static_assert(sizeof(shader_bokeh_blur) == 128U && alignof(shader_bokeh_blur) == 16U);

// --- [FILTERS]

typedef struct shader_kuwahara {
    shader_varying radius;
    float sharpness;
    float eccentricity;
    float uniformity MEANING("Standard deviation of the structure tensor smoothing in points");
} shader_kuwahara;

static_assert(sizeof(shader_kuwahara) == 80U && alignof(shader_kuwahara) == 16U);

// --- [OPTICS]

typedef struct shader_diffraction {
    uint32_t rays;
    uint32_t taps;
    float threshold;
} shader_diffraction;

static_assert(sizeof(shader_diffraction) == 12U && alignof(shader_diffraction) == 4U);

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
#include "graphics/shading/filter.h"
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

struct Blur_domain {
    float4 bounds;
    float2 texel;
    shader_blur_edge edge;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto pixel_sequence(const float2 position, const float texel, const uint count = 1U, const uint frame = 0U) {
    return sample_sequence(as_type<uint2>(int2(metal::floor(position / texel))), frame, 0U, count);
}

static inline auto pixel_bearing(const float2 position, const float texel) -> float2 { return bearing(math_tau * pixel_sequence(position, texel)(0U).square.x); }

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

static inline auto blur_budget(const float taps) -> float { return metal::min(taps, float(shader_blur_most_taps)); }

template <typename Tap>
[[gnu::always_inline]] static inline auto blur_disc(const Tap tap, const Blur_footprint footprint, const float texel, const uint frame = 0U) -> float4 {
    const uint count = uint(footprint_taps(disc_texels(footprint.radius, texel), blur_budget(footprint.taps)));
    const auto sequence = pixel_sequence(footprint.position, texel, count, frame);
    const float sigma = metal::min(footprint.sigma, level_deviation);
    const float held = 1.0F - gaussian_weight(1.0F, sigma);
    const auto gathered = [&](const uint index, const metal::float2x4 sum) {
        const float2 across = sequence(index).disc();
        const float inside = metal::length_squared(across);
        const float squared = -2.0F * sigma * sigma * metal::log(metal::max(metal::fma(-inside, held, 1.0F), FLT_EPSILON));
        return sum + tap(footprint.position + footprint.radius * metal::sqrt(safe_div(squared, inside, 1.0F)) * across, 1.0F);
    };
    return blur_average(footprint.radius > 0.0F ? fold(Steps<shader_blur_most_taps>(count), metal::float2x4(0.0F), gathered) : tap(footprint.position, 1.0F));
}

// --- [PICTURES]

template <typename Picture>
static inline auto blurred(const shader_bokeh_blur record, const Picture picture) {
    const float radius = metal::abs(picture.measured(record.radius));
    return picture.resolved(radius >= least_blur, [&] {
        const float2 stretch = float2(1.0F / record.pupil.iris.squeeze, 1.0F) * record.pupil.iris.circumradius;
        const float count = footprint_taps(disc_texels(radius * metal::max(stretch.x, stretch.y), picture.pixel()), blur_budget(record.taps));
        const float2 centered = picture.position() - picture.bounds().xy - 0.5F * picture.bounds().zw;
        const auto opening = lens_opening(record.pupil, field_offset(centered, picture.bounds().zw));
        const auto tap = picture.taps(shader_blur_edge_clamp);
        const metal::float2x4 sum = radial_sum(Steps<shader_blur_most_taps>(count), metal::float2x4(0.0F), float2(1.0F, 0.0F), math_golden_angle, [&](const float2 heading, const float index) {
            const float2 offset = stretch * heading * (radius * metal::sqrt((index + 0.5F) / count));
            const float4 color = tap(picture.position() + offset, 1.0F)[0];
            const float4 weight = opening(-offset / picture.pixel(), float4(radius / picture.pixel())) * highlight_weight(color, record.highlights);
            return metal::float2x4(color * weight, weight);
        });
        return safe_div(sum[0], sum[1], picture.original());
    });
}
#endif
