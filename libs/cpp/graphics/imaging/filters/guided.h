#pragma once

#include "data/parameters/parameter.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/sequences.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct imaging_guide_measure {
    imaging_light_weights light;
    float color PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Weight of a step in color beside a step in light, 0 for light alone. Two colors of equal light part above it") USUAL(0.0F, 2.0F);
    float black PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Light added before the guide is read in stops, so one tolerance serves shadow and light. 0 reads light as it is") USUAL(0.0F, 0.1F);

#ifdef __METAL_VERSION__
    auto operator()(const float4 stored) const -> float3 {
        const float3 rgb = unpremultiply(stored).rgb;
        const float level = light(rgb);
        const float lifted = metal::max(level, 0.0F) + black;
        const float scale = black > 0.0F ? M_LOG2E_F / lifted : 1.0F;
        const float3 seen(black > 0.0F ? metal::log2(lifted) : level, color * scale * (rgb.rb - level));
        return present(seen) ? seen : float3(0.0F);
    }
#endif
} imaging_guide_measure;

typedef struct imaging_guided {
    imaging_guide_measure guide;
    float tolerance PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Variance of the guide below which it counts as flat") USUAL(4.0e-4F, 0.09F);
    float radius PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Half width of the window, in whole texels of the reduced picture, or for a view in the units of its place") USUAL(1.0F, 32.0F);
} imaging_guided;

typedef enum __attribute__((enum_extensibility(closed))) imaging_guided_role : uint32_t {
    imaging_guided_role_picture,
    imaging_guided_role_guide MEANING("Picture whose edges are kept, at any size. The picture itself where absent"),
    imaging_guided_role_weights MEANING("Say of each place in the averages, in red, at any size"),
    imaging_guided_role_smoothed
} imaging_guided_role;

typedef struct SUBJECT(quality) imaging_guided_filter {
    imaging_guide_measure guide;
    float tolerance PARAMETER(parameter_unit_one, 0x1p-63F, 0x1p63F, "Step of the guide that counts as an edge") USUAL(0.02F, 0.3F);
    uint32_t radius PARAMETER(parameter_unit_pixel, 1U, 16384U, "Half width of the window") USUAL(4U, 64U);
    uint32_t reduction PARAMETER(parameter_unit_pixel, 0U, 16384U, "Pixels along a side of one texel of the averages, 0 to follow the radius") USUAL(0U, 8U);
    uint32_t scalar MEANING("1 to average the red channel alone");
} imaging_guided_filter;

static_assert(sizeof(imaging_guide_measure) == 20U && alignof(imaging_guide_measure) == 4U);
static_assert(sizeof(imaging_guided) == 28U && alignof(imaging_guided) == 4U);
static_assert(sizeof(imaging_guided_filter) == 36U && alignof(imaging_guided_filter) == 4U);

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t {
    imaging_guided_constant_scalar MEANING("Averages the red channel alone"),
    imaging_guided_constant_colored MEANING("Guide has color beside its light"),
    imaging_guided_constant_column MEANING("Averages columns in place of rows"),
    imaging_guided_constant_fitted MEANING("Turns the averages into lines over the guide")
};

PRESET(imaging_guide_measure, light_and_color) = {.light = {.rgb = {0.212639006F, 0.715168679F, 0.0721923154F}}, .color = 1.0F, .black = 0.0F};

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] RECORD(imaging_guided_role) size_t
    imaging_guided_filter_plan(const imaging_guided_filter* _Nonnull filter, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#else

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Moments {
    metal::float4x4 joint;
    float4 level;
    float3 squares;
    float3 products;

    static auto of(const float4 input, const float3 guide, const float weight) -> Moments {
        const float3 weighted = weight * guide;
        return {metal::float4x4(weighted.x * input, weighted.y * input, weighted.z * input, weight * input), float4(weighted, weight), weighted * guide, weighted.xxy * guide.yzz};
    }

    static auto repeated(const float4 lanes) -> metal::float4x4 { return metal::float4x4(float4(lanes.x), float4(lanes.y), float4(lanes.z), float4(lanes.w)); }

    template <typename Slice>
    [[gnu::always_inline]] static auto scalar(const Slice slice) -> Moments {
        return {repeated(slice(0U)), slice(1U), slice(2U).xyz, slice(3U).xyz};
    }

    friend auto operator+(const Moments& held, const Moments other) -> Moments {
        return {held.joint + other.joint, held.level + other.level, held.squares + other.squares, held.products + other.products};
    }

    friend auto operator*(const float share, const Moments held) -> Moments { return {share * held.joint, share * held.level, share * held.squares, share * held.products}; }

    auto line(const float tolerance) const -> metal::float4x4 {
        const float whole = 1.0F / metal::max(level.w, FLT_MIN);
        const float3 middle = whole * level.xyz;
        const float4 input = whole * joint[3];
        const metal::float3x4 shared(whole * joint[0] - middle.x * input, whole * joint[1] - middle.y * input, whole * joint[2] - middle.z * input);
        const float3 spread = metal::max(whole * squares - middle * middle, 0.0F) + tolerance;
        const float3 aside = whole * products - middle.xxy * middle.yzz;
        const float scale = 1.0F / (spread.x + spread.y + spread.z);
        const metal::float3x3 covariance(scale * float3(spread.x, aside.x, aside.y), scale * float3(aside.x, spread.y, aside.z), scale * float3(aside.y, aside.z, spread.z));
        const metal::float3x3 facing(metal::cross(covariance[1], covariance[2]), metal::cross(covariance[2], covariance[0]), metal::cross(covariance[0], covariance[1]));
        const metal::float3x4 slopes = shared * (facing * (scale / metal::dot(covariance[0], facing[0])));
        return metal::float4x4(slopes[0], slopes[1], slopes[2], input - slopes * middle);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto color_at(const metal::float4x4 line, const float3 guide) -> float4 {
    const float4 value = line * float4(guide, 1.0F);
    return value.a > 0.0F ? float4(value.rgb / metal::max(value.a, 1.0F), metal::min(value.a, 1.0F)) : float4(0.0F);
}

template <typename Tap>
[[gnu::always_inline]] static inline auto viewed(const float4 center, const imaging_guided record, const Tap tap) -> float4 {
    constexpr uint taps = 8U;
    const float3 guide = record.guide(center);
    const Moments sum = fold(Steps<taps>(), Moments::of(center, guide, 1.0F), [&](const uint index, const Moments held) {
        const float4 color = tap(record.radius * fibonacci_point(index, taps).disc());
        return held + Moments::of(color, record.guide(color), 1.0F);
    });
    return color_at(sum.line(record.tolerance), guide);
}

}

#endif
