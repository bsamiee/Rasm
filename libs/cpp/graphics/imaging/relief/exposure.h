#pragma once

#include "domain.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Relief_exposure {
    Relief_domain domain;
    float radius PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance within which relief shades a point") USUAL(0.001F, 0.1F);
    uint32_t slices PARAMETER(parameter_unit_one, 1, relief_slices, "Directions the horizon is traced along, 4 for a draft and 12 for a final") USUAL(4, 12);
    uint32_t steps PARAMETER(parameter_unit_one, 2, relief_steps, "Samples along each direction, 6 for a draft and 8 to 16 for a final") USUAL(6, 16);
} Relief_exposure;

typedef struct Relief_curvature {
    Relief_domain domain;
    float radius PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Radius of the disc the surface is averaged over before it is measured") USUAL(0.0005F, 0.02F);
} Relief_curvature;

typedef struct Relief_dose {
    packed_float4 landforms MEANING("Dose from ridges, corners, valleys and pits, negative to shield");
    packed_float3 facing MEANING("Dose from the direction this vector points to, y up as in normal maps");
    float occlusion PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Dose where no sky is seen") USUAL(0.0F, 4.0F);
} Relief_dose;

typedef struct Relief_doses {
    Relief_dose doses[4];
} Relief_doses;

static_assert(sizeof(Relief_exposure) == 28U && alignof(Relief_exposure) == 4U);
static_assert(sizeof(Relief_curvature) == 20U && alignof(Relief_curvature) == 4U);
static_assert(sizeof(Relief_dose) == 32U && alignof(Relief_dose) == 4U);
static_assert(sizeof(Relief_doses) == 128U && alignof(Relief_doses) == 4U);
static_assert(__builtin_offsetof(Relief_exposure, radius) == 16U && __builtin_offsetof(Relief_curvature, radius) == 16U);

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

    const Steps<relief_slices> steps(slices);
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

static inline auto horizon_slope(
    const metal::texture2d<float, metal::access::sample> heights, const Relief_exposure settings, const float2 at, const float height, const float2 along, const float tangent) -> float {
    struct Horizon {
        float slope;
        float octave;
    };

    const float2 texel_size = settings.domain.texel_size;
    const float spacing = metal::sqrt(texel_size.x * texel_size.y);
    const float2 ray = along * spacing / texel_size;
    const float reach = metal::min(texels(settings.domain, settings.radius), float(relief_side));
    const Steps<relief_steps> steps(reach >= 1.0F ? settings.steps : 0U);
    const float pace = metal::log2(reach) / float(metal::max(steps.count, 2U) - 1U);
    const float breadth = metal::log2(M_LN2_F * pace);
    const auto steeper = [&](const Horizon held, const float octave, const float halvings) {
        const float distance = metal::fast::exp2(octave);
        const float rise = domain_sample(heights, settings.domain, at + distance * ray, metal::max(0.0F, octave + breadth - halvings)).r - height;
        const float slope = rise / (distance * spacing);
        return slope > held.slope ? Horizon{slope, octave} : held;
    };
    const Horizon found = fold(steps, Horizon{tangent, -INFINITY}, [&](const uint step, const Horizon held) { return steeper(held, float(step) * pace, 0.0F); });
    return fold(Steps<FLT_MANT_DIG>(metal::ceil(found.octave + breadth)), found, [&](const uint step, const Horizon held) {
        const float halvings = float(step + 1U);
        const float aside = 0.5F * pace * metal::fast::exp2(-halvings);
        const Horizon nearer = steeper({0.0F, held.octave}, held.octave - aside, halvings);
        const Horizon best = steeper(nearer, held.octave + aside, halvings);
        return Horizon{metal::max(held.slope, best.slope), best.octave};
    }).slope;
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

static inline auto landforms(const float2 convexity) -> float4 {
    const float2 raised = metal::max(convexity, 0.0F);
    const float2 sunken = metal::max(-convexity.yx, 0.0F);
    return float4(raised.x - raised.y, raised.y, sunken.x - sunken.y, sunken.y);
}

static inline auto dose_coverage(const Relief_dose dose, const float4 landforms, const float3 normal, const float visibility) -> float {
    const float received = metal::dot(float4(dose.landforms), landforms) + metal::max(0.0F, metal::dot(float3(dose.facing), normal)) + dose.occlusion * (1.0F - visibility);
    return 1.0F - metal::fast::exp(-metal::max(0.0F, received));
}

#endif
