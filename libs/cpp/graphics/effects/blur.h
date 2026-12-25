#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../imaging/lens/lens.h"
#include "../shading/color.h"
#include "../shading/random/sequences.h"
#include "coverage.h"

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_blur_most_taps = 256, shader_blur_most_stages = 16, shader_diffraction_most_rays = 64 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum shader_blur_edge : uint32_t { shader_blur_edge_transparent = 0U, shader_blur_edge_clamp = 1U, shader_blur_edge_normalize = 2U } shader_blur_edge;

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

typedef enum shader_smear : uint32_t { shader_smear_straight = 0U, shader_smear_zoom = 1U, shader_smear_spin = 2U } shader_smear;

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

typedef struct shader_bokeh_blur {
    shader_varying radius;
    Lens_pupil pupil;
    float highlights;
    float taps;
} shader_bokeh_blur;

typedef struct shader_motion_blur {
    simd_float2 velocity;
    float shutter;
    float taper;
    float taps;
} shader_motion_blur;

static_assert(sizeof(shader_gaussian_blur) == 24U && alignof(shader_gaussian_blur) == 8U);
static_assert(sizeof(shader_kawase_blur) == 16U && alignof(shader_kawase_blur) == 4U);
static_assert(sizeof(shader_field_blur) == 80U && alignof(shader_field_blur) == 16U);
static_assert(sizeof(shader_backdrop_blur) == 20U && alignof(shader_backdrop_blur) == 4U);
static_assert(sizeof(shader_directional_blur) == 32U && alignof(shader_directional_blur) == 8U);
static_assert(sizeof(shader_spectral_blur) == 16U && alignof(shader_spectral_blur) == 8U);
static_assert(sizeof(shader_bokeh_blur) == 112U && alignof(shader_bokeh_blur) == 16U);
static_assert(sizeof(shader_motion_blur) == 24U && alignof(shader_motion_blur) == 8U);

// --- [FILTERS]

typedef struct shader_kuwahara {
    shader_varying radius;
    float sharpness;
    float eccentricity;
} shader_kuwahara;

typedef struct shader_bilateral {
    float sigma;
    float step;
} shader_bilateral;

static_assert(sizeof(shader_kuwahara) == 80U && alignof(shader_kuwahara) == 16U);
static_assert(sizeof(shader_bilateral) == 8U && alignof(shader_bilateral) == 4U);

// --- [OPTICS]

typedef struct shader_diffraction {
    uint32_t rays;
    uint32_t taps;
    float threshold;
} shader_diffraction;

typedef struct shader_chromatic_fringe {
    simd_float2 axis;
    float separation;
    float order;
    float taps;
} shader_chromatic_fringe;

static_assert(sizeof(shader_diffraction) == 12U && alignof(shader_diffraction) == 4U);
static_assert(sizeof(shader_chromatic_fringe) == 24U && alignof(shader_chromatic_fringe) == 8U);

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

static_assert(sizeof(shader_blur_stage) == 8U && alignof(shader_blur_stage) == 4U);
static_assert(sizeof(shader_blur_import) == 16U && alignof(shader_blur_import) == 8U);
static_assert(sizeof(shader_blur_raster) == 32U && alignof(shader_blur_raster) == 16U);
static_assert(sizeof(shader_surface_blur) == 128U && alignof(shader_surface_blur) == 16U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__
#include "../shading/filter.h"
#include "../shading/flow.h"
#include "../shading/hash.h"
#include "../shading/primitives.h"
#include "../shading/spectra.h"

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

struct Blur_axis {
    float2 direction;
    float texel;
    float stride;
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

template <typename Tap>
[[gnu::always_inline]] static inline auto blur_disc(const Tap tap, const Blur_footprint footprint, const float texel, const uint frame = 0U) -> float4 {
    const uint count = uint(footprint_taps(disc_texels(footprint.radius, texel), footprint.taps));
    const auto sequence = pixel_sequence(footprint.position, texel, count, frame);
    const float variance = footprint.sigma * footprint.sigma;
    const float held = 1.0F - gaussian_weight(1.0F, footprint.sigma);
    const auto gathered = [&](const uint index, const metal::float2x4 sum) {
        const float2 across = sequence(index).disc();
        const float inside = metal::length_squared(across);
        const float squared = -2.0F * variance * metal::log(metal::fma(-inside, held, 1.0F));
        return sum + tap(footprint.position + footprint.radius * metal::sqrt(safe_div(squared, inside, 1.0F)) * across, 1.0F);
    };
    return blur_average(footprint.radius > 0.0F ? fold(Steps<shader_blur_most_taps>(count), metal::float2x4(0.0F), gathered) : tap(footprint.position, 1.0F));
}

template <typename Tap>
[[gnu::always_inline]] static inline auto blur_gaussian(const Tap tap, const Blur_footprint footprint, const Blur_axis axis) -> float4 {
    const float stride = metal::max(1.0F, metal::floor(axis.stride));
    const float count = footprint_taps(footprint.radius / axis.texel, footprint.taps * stride);
    const float spacing = footprint.radius / count;
    const float sigma = footprint.sigma / spacing;
    const auto center = tap(footprint.position, 1.0F);
    const auto gathered = [&](const uint group, const metal::float2x4 sum) {
        const float index = 1.0F + stride * float(group);
        const float2 steps(index, metal::min(index + stride - 1.0F, count));
        const float2 weights = gaussian_weight(steps * steps, sigma) * float2(1.0F, steps.y - steps.x);
        const float weight = weights.x + weights.y;
        const float2 offset = axis.direction * (spacing * (index + weights.y / metal::max(weight, FLT_MIN)));
        return sum + tap(footprint.position + offset, weight) + tap(footprint.position - offset, weight);
    };
    return blur_average(footprint.radius > 0.0F ? fold(Steps<shader_blur_most_taps>(metal::ceil(count / stride)), center, gathered) : center);
}

template <typename Tap>
[[gnu::always_inline]] static inline auto blur_streak(const Tap tap, const float2 position, const float2 travel, const metal_shutter shutter, const float pixel, const float taps) -> float4 {
    const float count = footprint_taps(shutter.exposure * metal::length(travel) / metal::max(pixel, FLT_MIN), taps);
    const auto exposed = [&](const uint index, const metal::float2x4 sum) { return sum + tap(position + shutter((float(index) + 0.5F) / count, 0.5F) * travel, 1.0F); };
    return blur_average(count > 1.0F ? fold(Steps<shader_blur_most_taps>(count), metal::float2x4(0.0F), exposed) : tap(position, 1.0F));
}

static inline auto blur_shutter(const float exposure, const float taper) -> metal_shutter {
    return {.exposure = exposure, .interval = 1.0F, .opening = 0.5F * metal::saturate(taper), .closing = 0.5F * metal::saturate(taper), .phase = 0.0F, .readout = packed_float2(0.0F)};
}

static inline auto blur_direction(const shader_directional_blur blur, const float2 position, const float4 bounds) -> float2 {
    const float2 local = position - bounds.xy - blur.center * bounds.zw;
    const float2 zoom = local / metal::max(metal::length(local), 0.5F * metal::length(bounds.zw));
    return blur.radius * (blur.smear == shader_smear_straight ? bearing(blur.angle) : blur.smear == shader_smear_zoom ? zoom : float2(-zoom.y, zoom.x));
}

static inline auto blur_tint(const float4 color, const shader_backdrop_blur backdrop, const float4 tint) -> float4 {
    const float3 saturated = backdrop.brightness * metal::mix(float3(rec709_luma(color.rgb)), color.rgb, backdrop.saturation);
    return float4(metal::mix(saturated, tint.rgb * color.a, tint.a), color.a);
}

// --- [PICTURES]

constexpr constant float least_blur = 0.25F;

template <typename Picture>
static inline auto blurred(const shader_gaussian_blur record, const Picture picture) {
    return picture.resolved(record.radius >= least_blur, [&] {
        const Blur_footprint footprint{picture.position(), record.radius, record.taps, record.sigma};
        return metal::all(record.direction == 0.0F) ? picture.soft(record.radius, record.sigma / record.radius, record.taps, record.edge)
                                                    : blur_gaussian(picture.taps(record.edge), footprint, Blur_axis{record.direction, picture.step(record.direction), picture.stride()});
    });
}

template <typename Picture>
static inline auto blurred(const shader_field_blur record, const Picture picture) {
    const float radius = metal::abs(picture.measured(record.radius));
    return picture.resolved(radius >= least_blur, [&] { return picture.soft(radius, 0.5F, record.taps, record.edge); });
}

template <typename Picture>
static inline auto blurred(const shader_backdrop_blur record, const Picture picture) {
    return picture.resolved(record.radius >= 0.0F, [&] {
        return picture.tinted(record.radius >= least_blur ? picture.soft(record.radius, record.falloff, record.taps, shader_blur_edge_normalize) : picture.original(), record);
    });
}

template <typename Picture>
static inline auto blurred(const shader_directional_blur record, const Picture picture) {
    return picture.resolved(record.radius >= least_blur, [&] {
        return blur_streak(picture.taps(record.edge), picture.position(), blur_direction(record, picture.position(), picture.bounds()), blur_shutter(2.0F, record.taper), picture.pixel(), record.taps);
    });
}

template <typename Picture>
static inline auto blurred(const shader_motion_blur record, const Picture picture) {
    return picture.resolved(record.shutter * metal::length(record.velocity) >= 2.0F * least_blur, [&] {
        return blur_streak(picture.taps(shader_blur_edge_clamp), picture.position(), record.velocity, blur_shutter(record.shutter, record.taper), picture.pixel(), record.taps);
    });
}

template <typename Picture>
[[gnu::always_inline]] static inline auto blur_dispersed(const Picture picture, const float2 axis, const float taps, const shader_blur_edge edge) {
    const auto tap = picture.taps(edge);
    return picture.resolved(present(axis) && metal::length(axis) >= 0.1F * picture.pixel(), [&] {
        return dispersed_along([&](const float2 at) { return tap(at, 1.0F); }, picture.position(), axis, picture.pixel(), taps, picture.gamut());
    });
}

template <typename Picture>
static inline auto blurred(const shader_spectral_blur record, const Picture picture) {
    return blur_dispersed(picture, record.axis, record.taps, record.edge);
}

template <typename Picture>
static inline auto blurred(const shader_chromatic_fringe record, const Picture picture) {
    const float2 field = 2.0F * (picture.position() - picture.bounds().xy) / picture.bounds().zw - 1.0F;
    const float corner = metal::length(field) * M_SQRT1_2_F;
    const float2 radial = corner > 0.0F ? field * (metal::powr(corner, record.order - 1.0F) * M_SQRT1_2_F) : float2(0.0F);
    return blur_dispersed(picture, record.separation * (metal::any(record.axis != 0.0F) ? record.axis : radial), record.taps, shader_blur_edge_clamp);
}

template <typename Picture>
static inline auto blurred(const shader_kawase_blur record, const Picture picture) {
    return picture.resolved(record.radius >= least_blur, [&] {
        const auto tap = picture.taps(record.edge);
        const auto shared = [&](const float2 offset, const float share) {
            const auto sample = tap(picture.position() + offset, share);
            return sample * (record.karis == 0U ? 1.0F : karis_weight(blur_average(sample)));
        };
        return blur_average(fold(Steps<shader_blur_most_stages>(record.stages), shared(float2(0.0F), 4.0F), [&](const uint stage, const metal::float2x4 sum) {
            return sum + kawase_ring<true>(shared, float2(0.45F * record.radius * metal::exp2(-float(stage))));
        }));
    });
}

template <typename Picture>
static inline auto blurred(const shader_bokeh_blur record, const Picture picture) {
    const float radius = metal::abs(picture.measured(record.radius));
    return picture.resolved(radius >= least_blur, [&] {
        const float2 stretch = float2(1.0F / record.pupil.iris.squeeze, 1.0F) * record.pupil.iris.circumradius;
        const Steps<shader_blur_most_taps> taps(footprint_taps(disc_texels(radius * metal::max(stretch.x, stretch.y), picture.pixel()), record.taps));
        const float2 centered = picture.position() - picture.bounds().xy - 0.5F * picture.bounds().zw;
        const auto opening = lens_opening(record.pupil, field_offset(centered, picture.bounds().zw));
        const auto tap = picture.taps(shader_blur_edge_clamp);
        const metal::float2x4 sum = radial_sum(taps, metal::float2x4(0.0F), float2(1.0F, 0.0F), math_golden_angle, [&](const float2 heading, const float index) {
            const float2 offset = stretch * heading * (radius * metal::sqrt((index + 0.5F) / float(taps.count)));
            const float4 color = tap(picture.position() + offset, 1.0F)[0];
            const float4 weight = opening(-offset / picture.pixel(), float4(radius / picture.pixel())) * highlight_weight(color, record.highlights);
            return metal::float2x4(color * weight, weight);
        });
        return safe_div(sum[0], sum[1], picture.original());
    });
}
#endif
