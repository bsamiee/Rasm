#pragma once

#include "domain.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Relief_sky_view {
    float radius PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance within which relief shades a point") USUAL(0.001F, 0.1F);
    uint32_t slices PARAMETER(parameter_unit_one, 0, relief_slices, "Directions the horizon is traced along, 0 for the usual count") USUAL(4, 12);
    uint32_t steps PARAMETER(parameter_unit_one, 0, relief_steps, "Samples along each direction, 0 for the usual count") USUAL(6, 16);
} Relief_sky_view;

static_assert(sizeof(Relief_sky_view) == 12U && alignof(Relief_sky_view) == 4U);

#ifdef __METAL_VERSION__

#include "graphics/shading/numerics/iteration.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Mean direction of the open sky, right, down and outward, then the share of its light that arrives") template <typename Horizon>
static inline auto sky_view(const float2 slope, const uint slices, const Horizon horizon) -> float4 {
    struct Sky {
        float3 bent;
        float2 flux;
    };

    const Steps<relief_slices> steps(slices > 0U ? slices : uint(relief_directions));
    const auto [bent, flux] = fold(steps, Sky{}, [&](const uint slice, const Sky held) {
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
        return Sky{held.bent + float3(along * (lateral.x - lateral.y), axial.x + axial.y), held.flux + float2(seen.x + seen.y, whole.x + whole.y)};
    });
    const float4 sky(bent, flux.x / flux.y);
    return present(sky) ? float4(safe_normalize(bent), metal::saturate(sky.w)) : float4(0.0F, 0.0F, 1.0F, 1.0F);
}

template <typename Sampled>
static inline auto horizon_slope(const Sampled sampled, const float2 texel_size, const Relief_sky_view settings, const float height, const float2 along, const float tangent) -> float {
    struct Horizon {
        float slope;
        float octave;
    };

    const float2 direction = safe_div(along, texel_size);
    const float density = metal::length(direction);
    const float2 ray = safe_div(direction, float2(density));
    const float reach = metal::min(settings.radius * density, float(relief_side));
    const uint samples = settings.steps > 0U ? metal::max(settings.steps, 2U) : uint(relief_directions);
    const Steps<relief_steps> steps(reach >= 1.0F ? samples : 0U);
    const float farthest = metal::log2(metal::max(reach, 1.0F));
    const float pace = farthest / float(metal::max(steps.count, 2U) - 1U);
    const float breadth = metal::log2(metal::max(M_LN2_F * pace, FLT_MIN));
    const auto steeper = [&](const Horizon held, const float octave, const float halvings) {
        const float distance = metal::fast::exp2(octave);
        const float rise = sampled(distance * ray, metal::max(0.0F, octave + breadth - halvings)) - height;
        const float slope = rise * density / distance;
        return slope > held.slope ? Horizon{slope, octave} : held;
    };
    const Horizon found = fold(steps, Horizon{tangent, -INFINITY}, [&](const uint step, const Horizon held) { return steeper(held, float(step) * pace, 0.0F); });
    return fold(Steps<FLT_MANT_DIG>(metal::ceil(found.octave + breadth)), found, [&](const uint step, const Horizon held) {
        const float halvings = float(step + 1U);
        const float aside = 0.5F * pace * metal::fast::exp2(-halvings);
        const Horizon nearer = steeper(held, metal::max(held.octave - aside, 0.0F), halvings);
        return steeper(nearer, metal::min(held.octave + aside, farthest), halvings);
    }).slope;
}

static inline auto horizon_slope(const metal::texture2d<float, metal::access::sample> heights,
    const Relief_domain domain,
    const Relief_sky_view settings,
    const float2 at,
    const float height,
    const float2 along,
    const float tangent) -> float {
    const auto sampled = [&](const float2 offset, const float level) { return domain_sample(heights, domain, at + offset, level).r; };
    return horizon_slope(sampled, float2(domain.texel_size), settings, height, along, tangent);
}

static inline auto sky_view(const metal::texture2d<float, metal::access::sample> heights, const Relief_domain domain, const Relief_sky_view settings, const uint2 pixel) -> float4 {
    const float2 at = shading::sample_position(pixel);
    const float height = heights.read(pixel).r;
    return sky_view(
        surface_slope(heights, domain, pixel), settings.slices, [&](const float2 along, const float tangent) { return horizon_slope(heights, domain, settings, at, height, along, tangent); });
}

#endif
