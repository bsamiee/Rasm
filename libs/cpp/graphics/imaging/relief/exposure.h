#pragma once

#include "graphics/imaging/relief/domain.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Relief_exposure {
    float radius PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance within which relief shades a point") USUAL(0.001F, 0.1F);
    uint32_t slices PARAMETER(parameter_unit_one, 0, relief_slices, "Directions the horizon is traced along, 0 for the usual count") USUAL(4, 12);
    uint32_t steps PARAMETER(parameter_unit_one, 0, relief_steps, "Samples along each direction, 0 for the usual count") USUAL(6, 16);
} Relief_exposure;

typedef struct Relief_curvature {
    float radius PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Radius of the disc the surface is averaged over before it is measured") USUAL(0.0005F, 0.02F);
} Relief_curvature;

static_assert(sizeof(Relief_exposure) == 12U && alignof(Relief_exposure) == 4U);
static_assert(sizeof(Relief_curvature) == 4U && alignof(Relief_curvature) == 4U);

#ifdef __METAL_VERSION__

struct Principal_curvature {
    float2 convexity;
    float2 axis;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [HORIZONS]

template <typename Horizon>
static inline auto sky_exposure(const float2 slope, const uint slices, const Horizon horizon) -> float4 {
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

static inline auto horizon_slope(const metal::texture2d<float, metal::access::sample> heights,
    const Relief_domain domain,
    const Relief_exposure settings,
    const float2 at,
    const float height,
    const float2 along,
    const float tangent) -> float {
    struct Horizon {
        float slope;
        float octave;
    };

    const float2 direction = safe_div(along, float2(domain.texel_size));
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
        const float rise = domain_sample(heights, domain, at + distance * ray, metal::max(0.0F, octave + breadth - halvings)).r - height;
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

static inline auto sky_exposure(const metal::texture2d<float, metal::access::sample> heights, const Relief_domain domain, const Relief_exposure settings, const uint2 pixel) -> float4 {
    const float2 at = shading::sample_position(pixel);
    const float height = heights.read(pixel).r;
    const float4 sky = sky_exposure(
        surface_slope(heights, domain, pixel), settings.slices, [&](const float2 along, const float tangent) { return horizon_slope(heights, domain, settings, at, height, along, tangent); });
    return float4(raster_up(sky.xyz), sky.w);
}

// --- [CURVATURE]

static inline auto principal_curvature(const Dual<2> surface, const float2 texel_size) -> Principal_curvature {
    const float2 p = safe_div(surface.slope, texel_size);
    const float3 metric(1.0F + p.x * p.x, p.x * p.y, 1.0F + p.y * p.y);
    const float determinant = 1.0F + metal::length_squared(p);
    const float3 bend = safe_div(float3(surface.curvature[0], surface.curvature[1].y), float3(texel_size.x * texel_size, texel_size.y * texel_size.y));
    const float3 form = -bend * metal::rsqrt(determinant);
    const float mean = 0.5F * metal::dot(form, float3(metric.z, -2.0F * metric.y, metric.x)) / determinant;
    const float gauss = (form.x * form.z - form.y * form.y) / determinant;
    const float spread = metal::sqrt(metal::max(0.0F, mean * mean - gauss));
    const float3 residual = form - (mean + spread) * metric;
    const float2 first(-residual.y, residual.x);
    const float2 second(-residual.z, residual.y);
    const float2 axis = safe_normalize(metal::length_squared(first) > metal::length_squared(second) ? first : second);
    return present(mean) ? Principal_curvature{mean + float2(spread, -spread), axis} : Principal_curvature{};
}

#endif
