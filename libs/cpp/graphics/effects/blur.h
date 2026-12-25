#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../imaging/lens/lens.h"
#include "../shading/color.h"
#include "../shading/parameter.h"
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

typedef struct shader_kawase_blur {
    float radius;
    float stages;
    uint32_t karis;
    shader_blur_edge edge;
} shader_kawase_blur;

typedef struct shader_field_blur {
    shader_varying radius;
    simd_float2 direction MEANING("Axis one of two passes blurs along, zero to blur a disc in one pass");
    float deviation PARAMETER(parameter_unit_one, 0.01F, INFINITY, "Standard deviation as a share of the radius") USUAL(0.3F, 0.5F);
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
    simd_float2 travel MEANING("Points from the middle of the path to its end, the same at every place");
    simd_float2 center MEANING("Place the zoom and the spin leave still, as a share of the picture");
    float zoom MEANING("Points the path adds away from the center at the rim, toward it below 0");
    float spin MEANING("Points the path adds around the center at the rim");
    float order PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Power of the distance from the center by which zoom and spin grow, 1 for a turning or approaching picture");
    float roundness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shape of the rim through the corners, 1 a circle and 0 an ellipse with the sides of the picture");
    float taper PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the exposure in which the shutter opens and closes");
    float dispersion PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light that parts into its wavelengths along the path");
    float taps PARAMETER(parameter_unit_one, 1.0F, 256.0F, "Most reads of the picture");
    shader_blur_edge edge;
} shader_directional_blur;

typedef struct shader_bokeh_blur {
    shader_varying radius;
    Lens_pupil pupil;
    float highlights;
    float taps;
} shader_bokeh_blur;

static_assert(sizeof(shader_kawase_blur) == 16U && alignof(shader_kawase_blur) == 4U);
static_assert(sizeof(shader_field_blur) == 96U && alignof(shader_field_blur) == 16U);
static_assert(sizeof(shader_backdrop_blur) == 20U && alignof(shader_backdrop_blur) == 4U);
static_assert(sizeof(shader_directional_blur) == 48U && alignof(shader_directional_blur) == 8U);
static_assert(__builtin_offsetof(shader_directional_blur, zoom) == 16U && __builtin_offsetof(shader_directional_blur, edge) == 44U);
static_assert(sizeof(shader_bokeh_blur) == 112U && alignof(shader_bokeh_blur) == 16U);

// --- [FILTERS]

typedef struct shader_kuwahara {
    shader_varying radius;
    float sharpness;
    float eccentricity;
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

typedef struct shader_blur_stage {
    float radius MEANING("Points between neighboring taps");
    float outer PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Spacings from the middle to the outer taps of a reduction, 2 for thirteen taps and 0 for five");
    uint32_t karis MEANING("1 weighs each group of taps down by its luminance, which keeps single bright pixels from flickering");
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

static_assert(sizeof(shader_blur_stage) == 12U && alignof(shader_blur_stage) == 4U);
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

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float least_blur = 0.25F;
constexpr constant float least_dispersion = 0.2F;
constexpr constant float level_deviation = 16.0F;
constexpr constant float kawase_reach = 0.45F;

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

template <typename Tap>
[[gnu::always_inline]] static inline auto blur_gaussian(const Tap tap, const Blur_footprint footprint, const Blur_axis axis) -> float4 {
    const float count = footprint_taps(footprint.radius / axis.texel, blur_budget(footprint.taps) * axis.stride);
    const float spacing = footprint.radius / count;
    const float sigma = footprint.sigma / spacing;
    const auto center = tap(footprint.position, 1.0F);
    const auto gathered = [&](const uint group, const metal::float2x4 sum) {
        const float index = 1.0F + axis.stride * float(group);
        const float2 steps(index, metal::min(index + axis.stride - 1.0F, count));
        const float2 weights = gaussian_weight(steps * steps, sigma) * float2(1.0F, steps.y - steps.x);
        const float weight = weights.x + weights.y;
        const float2 offset = axis.direction * (spacing * (index + weights.y / metal::max(weight, FLT_MIN)));
        return sum + tap(footprint.position + offset, weight) + tap(footprint.position - offset, weight);
    };
    return blur_average(footprint.radius > 0.0F ? fold(Steps<shader_blur_most_taps>(metal::ceil(count / axis.stride)), center, gathered) : center);
}

static inline auto blur_travel(const shader_directional_blur blur, const float2 position, const float4 bounds) -> float2 {
    const float2 rim = metal::mix(M_SQRT1_2_F * bounds.zw, float2(0.5F * metal::length(bounds.zw)), blur.roundness);
    const float2 place = (position - bounds.xy - blur.center * bounds.zw) / rim;
    const float distance = metal::length(place);
    const float2 outward = distance > 0.0F ? place * (metal::powr(metal::min(distance, 1.0F), blur.order - 1.0F) / metal::max(distance, 1.0F)) : float2(0.0F);
    return blur.travel + blur.zoom * outward + blur.spin * float2(-outward.y, outward.x);
}

static inline auto blur_tint(const float4 color, const shader_backdrop_blur backdrop, const float4 tint) -> float4 {
    const float3 saturated = backdrop.brightness * metal::mix(float3(rec709_luma(color.rgb)), color.rgb, backdrop.saturation);
    return float4(metal::mix(saturated, tint.rgb * color.a, tint.a), color.a);
}

// --- [PICTURES]

template <typename Picture>
static inline auto smoothed(const Picture picture, const Blur_footprint footprint, const float2 direction, const shader_blur_edge edge) {
    return picture.resolved(footprint.radius >= least_blur, [&] {
        return metal::all(direction == 0.0F) ? picture.soft(footprint.radius, footprint.sigma / footprint.radius, footprint.taps, edge)
                                             : blur_gaussian(picture.taps(edge), footprint, Blur_axis{direction, picture.step(direction), picture.stride()});
    });
}

template <typename Picture>
static inline auto blurred(const shader_field_blur record, const Picture picture) {
    const float radius = metal::abs(picture.measured(record.radius));
    return picture.resolved(radius >= least_blur, [&] {
        const auto along = [&] {
            const Blur_axis axis{record.direction, picture.step(record.direction), picture.stride()};
            return blur_gaussian(picture.taps(record.edge), Blur_footprint{picture.position(), radius, record.taps, record.deviation * radius}, axis);
        };
        return present(record.direction) ? along() : picture.soft(radius, record.deviation, record.taps, record.edge);
    });
}

template <typename Picture>
static inline auto blurred(const shader_backdrop_blur record, const Picture picture) {
    return picture.resolved(record.radius >= 0.0F, [&] {
        return picture.tinted(record.radius >= least_blur ? picture.soft(record.radius, record.falloff, record.taps, shader_blur_edge_normalize) : picture.original(), record);
    });
}

template <typename Picture>
static inline auto blurred(const shader_directional_blur record, const Picture picture) {
    const float2 travel = blur_travel(record, picture.position(), picture.bounds());
    const float length = 2.0F * metal::length(travel) / picture.pixel();
    return picture.resolved(present(travel) && length >= (record.dispersion > 0.0F ? least_dispersion : 1.0F), [&] {
        const auto tap = picture.taps(record.edge);
        const float ramp = 0.5F * metal::saturate(record.taper);
        const metal_shutter shutter{.exposure = 2.0F, .interval = 1.0F, .opening = ramp, .closing = ramp, .phase = 0.0F, .readout = packed_float2(0.0F)};
        const float count = footprint_taps(length, blur_budget(record.taps));
        const auto exposed = [&] {
            return blur_average(fold(Steps<shader_blur_most_taps>(count), metal::float2x4(0.0F), [&](const uint index, const metal::float2x4 sum) {
                return sum + tap(picture.position() + shutter((float(index) + 0.5F) / count, 0.5F) * travel, 1.0F);
            }));
        };
        const auto parted = [&] { return dispersed_along([&](const float2 at) { return tap(at, 1.0F); }, picture.position(), travel, picture.pixel(), blur_budget(record.taps), picture.gamut()); };
        return metal::mix(record.dispersion < 1.0F ? exposed() : float4(0.0F), record.dispersion > 0.0F ? parted() : float4(0.0F), metal::saturate(record.dispersion));
    });
}

template <typename Picture>
static inline auto blurred(const shader_kawase_blur record, const Picture picture) {
    return picture.resolved(record.radius >= least_blur, [&] {
        const auto shared = [&, tap = picture.taps(record.edge)](const float2 offset, const float share) {
            const auto sample = tap(picture.position() + offset, share);
            return sample * (record.karis == 0U ? 1.0F : karis_weight(blur_average(sample)));
        };
        return blur_average(fold(Steps<shader_blur_most_stages>(record.stages), shared(float2(0.0F), 4.0F), [&](const uint stage, const metal::float2x4 sum) {
            return sum + kawase_ring(shared, float2(kawase_reach * record.radius * metal::exp2(-float(stage))));
        }));
    });
}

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
