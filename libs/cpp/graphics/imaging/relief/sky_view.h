#pragma once

#include "data/parameters/parameter.h"
#include "graphics/shading/primitives.h"

#include "domain.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct imaging_relief_sky_view {
    float radius PARAMETER(parameter_unit_meter, 0.0F, 1.0e6F, "Distance within which relief shades a point") USUAL(0.001F, 0.1F);
    uint32_t slices PARAMETER(parameter_unit_one, 0, imaging_relief_slices, "Directions the horizon is traced along, 0 for the usual count") USUAL(4, 12);
    uint32_t steps PARAMETER(parameter_unit_one, 0, imaging_relief_steps, "Samples along each direction, 0 for the usual count") USUAL(6, 16);
} imaging_relief_sky_view;

static_assert(sizeof(imaging_relief_sky_view) == 12U && alignof(imaging_relief_sky_view) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline uint32_t imaging_relief_count(uint32_t stated, uint32_t least) {
    const uint32_t usual = imaging_relief_directions;
    const uint32_t count = stated == 0U ? usual : stated;
    return count < least ? least : count;
}

#ifdef __METAL_VERSION__

MEANING("Mean direction of the open sky, right, down and outward, then the share of its light that arrives") template <typename Horizon>
static inline auto sky_view(const float2 slope, const uint slices, const Horizon horizon) -> float4 {
    const Steps<imaging_relief_slices> steps(imaging_relief_count(slices, 1U));
    const metal::float2x3 found = fold(steps, metal::float2x3(0.0F), [&](const uint slice, const metal::float2x3 held) {
        const float2 along = bearing(M_PI_F * (float(slice) + 0.5F) / float(steps.count));
        const float2 tangent = metal::dot(slope, along) * float2(1.0F, -1.0F);
        const float2 rise(horizon(along, metal::max(0.0F, tangent.x)), horizon(-along, metal::max(0.0F, tangent.y)));
        const float2 sine = metal::fast::rsqrt(1.0F + rise * rise);
        const float2 cosine = rise * sine;
        const float2 cubed = sine * sine * sine;
        const float2 lateral = cubed - tangent * (cosine * (cosine * cosine - 3.0F) + 2.0F);
        const float2 axial = 1.0F - cosine * cosine * cosine - tangent * cubed;
        const float2 seen = sine * sine + tangent * (metal::fast::atan(rise) + cosine * sine);
        const float2 whole = 1.0F + tangent * metal::fast::atan(tangent);
        return held + metal::float2x3(float3(along * (lateral.x - lateral.y), axial.x + axial.y), float3(seen.x + seen.y, whole.x + whole.y, 0.0F));
    });
    const float4 sky(found[0], found[1].x / found[1].y);
    return present(sky) ? float4(safe_normalize(sky.xyz), metal::saturate(sky.w)) : float4(0.0F, 0.0F, 1.0F, 1.0F);
}

MEANING("Steepest rise along a way, met at whole steps and then closer and closer around the steepest of them until a pixel parts two samples. The way gives the distance of a step in pixels, then "
        "the octaves of pixels up to the next") template <uint Most, typename Way, typename Rise>
static inline auto steepest_rise(const Steps<Most> steps, const float least, const Way way, const Rise rise) -> float {
    struct Horizon {
        float slope;
        float step;
        float octaves;
    };

    const float last = float(metal::max(steps.count, 1U) - 1U);
    const auto steeper = [&](const Horizon held, const float step, const float halvings) {
        const float2 place = way(step);
        const float slope = rise(place.x, metal::max(0.0F, place.y - halvings));
        return slope > held.slope ? Horizon{slope, step, place.y} : held;
    };
    const Horizon found = fold(steps, Horizon{least, 0.0F, -INFINITY}, [&](const uint step, const Horizon held) { return steeper(held, float(step), 0.0F); });
    return fold(Steps<FLT_MANT_DIG>(metal::ceil(found.octaves)), found, [&](const uint index, const Horizon held) {
        const float halvings = float(index + 1U);
        const float aside = 0.5F * metal::fast::exp2(-halvings);
        const Horizon nearer = steeper(held, metal::max(held.step - aside, 0.0F), halvings);
        return steeper(nearer, metal::min(held.step + aside, last), halvings);
    }).slope;
}

template <typename Sampled>
static inline auto horizon_slope(const Sampled sampled, const float2 texel_size, const imaging_relief_sky_view settings, const float height, const float2 along, const float tangent) -> float {
    const float2 direction = safe_div(along, texel_size);
    const float density = metal::length(direction);
    const float2 ray = safe_div(direction, float2(density));
    const float reach = metal::min(settings.radius * density, float(imaging_relief_side));
    const uint samples = imaging_relief_count(settings.steps, 2U);
    const Steps<imaging_relief_steps> steps(reach >= 1.0F ? samples : 0U);
    const float pace = metal::log2(metal::max(reach, 1.0F)) / float(metal::max(steps.count, 2U) - 1U);
    const float breadth = metal::log2(metal::max(M_LN2_F * pace, FLT_MIN));
    const auto way = [&](const float step) { return float2(metal::fast::exp2(step * pace), metal::fma(step, pace, breadth)); };
    return steepest_rise(steps, tangent, way, [&](const float distance, const float level) { return (sampled(distance * ray, level) - height) * density / distance; });
}

#endif
