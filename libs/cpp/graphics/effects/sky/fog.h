#pragma once

#include "air.h"
#include "graphics/imaging/patterns/density.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/light/media.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_sky_most_fogs = 8, effect_sky_most_fog_samples = 64 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(light) effect_sky_fog {
    imaging_density_transfer paint MEANING("Color by thickness, and the glow around the sun. An extinction below 0 and a full share of the light behind lay it over a picture like a veil");
    metal_varying_parameters density MEANING("Factor on the extinction over the picture");
    metal_varying_parameters cover MEANING("Share of the fog over the ground");
    metal_packed_float3x2 within MEANING("Meters from its origin along x and z to shares of the picture that cover follows");
    metal_noise_source_parameters noise MEANING("Billows, in meters");
    metal_seed_parameters seed;
    float variation PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Swing of the density around its mean by the billows") USUAL(0.0F, 2.0F);
    uint32_t samples PARAMETER(parameter_unit_one, 1, effect_sky_most_fog_samples, "Places along a ray where billows and cover are read") USUAL(6, 16) SUBJECT(quality);
    packed_float3 travel MEANING("Meters from the ground under the eye to the origin of the fog, which wind and a moving camera change");
    packed_float3 toward MEANING("Unit direction toward the light it glows around, y up");
    float extinction PARAMETER(parameter_unit_per_meter, 0.0F, INFINITY, "Light lost along a meter where it is densest. 3.912 over the distance at which a dark hill fades") USUAL(1.0e-4F, 0.05F);
    float height PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Height above that ground up to which it is full, or the middle of a layer. Infinite for even fog");
    float thickness PARAMETER(parameter_unit_meter, 0.1F, INFINITY, "Rise over which it thins") USUAL(5.0F, 2000.0F);
    effect_sky_profile profile;
    float start PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance from the eye at which it begins");
    float cutoff PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance from the eye beyond which there is none, 0 for no end");
    uint32_t reserved;
} effect_sky_fog;

static_assert(sizeof(effect_sky_fog) == 328U && alignof(effect_sky_fog) == 8U && __builtin_offsetof(effect_sky_fog, noise) == 128U && __builtin_offsetof(effect_sky_fog, travel) == 276U);

#ifdef __METAL_VERSION__

struct Fog_ray {
    float altitude;
    float slope;

    static auto along(const Ray sight) -> Fog_ray {
        constexpr float level = 1.0e-12F;
        return {sight.origin.y, metal::abs(sight.direction.y) < level ? metal::copysign(level, sight.direction.y) : sight.direction.y};
    }

    auto at(const float distance) const -> float { return metal::fma(slope, distance, altitude); }

    auto between(const float lowest, const float highest, const shading::Ray_interval crossed) const -> shading::Ray_interval {
#pragma METAL fp math_mode(safe)
        const float2 reached = (float2(lowest, highest) - altitude) / slope;
        return {metal::max(crossed.first, metal::min(reached.x, reached.y)), metal::min(crossed.last, metal::max(reached.x, reached.y))};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto patchy(const constant effect_sky_fog& fog) -> bool { return fog.cover.least != 1.0F && !metal::is_null_texture(fog.cover.coverage); }

static inline auto fog_density(const constant effect_sky_fog& fog, const float start, const float end) -> float {
#pragma METAL fp math_mode(safe)
    const float low = (metal::min(start, end) - fog.height) / fog.thickness;
    const float run = metal::abs(end - start) / fog.thickness;
    return fog.profile == effect_sky_profile_layer ? effect_sky_layer_density(low, run) : effect_sky_falling_density(low, run);
}

static inline auto fog_depth(const constant effect_sky_fog& fog, const Fog_ray ray, const shading::Ray_interval crossed) -> float {
    return fog.extinction * crossed.length() * fog_density(fog, ray.at(crossed.first), ray.at(crossed.last));
}

template <typename Share>
static inline auto uneven_fog_depth(const constant effect_sky_fog& fog, const Fog_ray ray, const shading::Ray_interval crossed, const Share share) -> float {
#pragma METAL fp math_mode(safe)
    constexpr float faint = 6.0F;
    constexpr float opaque = 8.0F;

    struct Reached {
        float depth;
        float edge;
    };

    const bool layered = fog.profile == effect_sky_profile_layer;
    const shading::Ray_interval dense = ray.between(layered ? fog.height - fog.thickness : -INFINITY, fog.height + (layered ? fog.thickness : faint * fog.thickness), crossed);
    const float entered = ray.at(dense.first);
    const float scale = metal::min(fog.thickness / metal::abs(ray.slope) + 1.0F / fog.extinction, 1.0F / (fog.extinction * fog_density(fog, entered, entered)));
    const float growth = log1p(metal::min(dense.length(), patchy(fog) ? INFINITY : opaque * scale) / scale);
    const Steps<effect_sky_most_fog_samples> steps(fog.samples);
    const auto place = [&](const float at) { return metal::fma(scale, expm1(at * growth), dense.first); };
    return fold(steps, Reached{0.0F, crossed.first}, [&](const uint index, const Reached held) {
        const float last = index + 1U < steps.count ? place(float(index + 1U) / float(steps.count)) : crossed.last;
        const float taken = fog_depth(fog, ray, {held.edge, last});
        return Reached{taken > 0.0F ? metal::fma(taken, share(place((float(index) + 0.5F) / float(steps.count))), held.depth) : held.depth, last};
    }).depth;
}

[[gnu::always_inline]] static inline auto fog_over(const float4 color, const Ray sight, const Ray beside, const float distance, const float2 uv, const constant effect_sky_fog& fog) -> float4 {
    constexpr float farthest = 1.0e7F;
    const float density = varied(fog.density, uv);
    const shading::Ray_interval crossed{fog.start, metal::min(distance, fog.cutoff > 0.0F ? fog.cutoff : farthest)};
    const auto share = [&](const float place) {
        const float3 point = sight.origin + sight.direction * place - float3(fog.travel);
        const float covered = varied(fog.cover, transform(fog.within) * float3(point.xz, 1.0F));
        const auto billowed = [&] {
            const float pixel = metal::length(beside.origin - sight.origin + (beside.direction - sight.direction) * place);
            return modulated(noise_sample(fog.noise, float4(point.xz, point.y, 0.0F), seeded(fog.seed), pixel).value, fog.variation);
        };
        return covered > 0.0F && fog.variation != 0.0F ? covered * billowed() : covered;
    };
    const auto fogged = [&] {
        const Fog_ray ray = Fog_ray::along(sight);
        const float depth = density * (fog.variation == 0.0F && !patchy(fog) ? fog.cover.value * fog_depth(fog, ray, crossed) : uneven_fog_depth(fog, ray, crossed, share));
        const float coverage = -expm1(-depth);
        const float cosine = metal::clamp(metal::dot(sight.direction, float3(fog.toward)), -1.0F, 1.0F);
        const imaging_density_transfer paint = fog.paint;
        return paint(Density_tone{.density = coverage, .cosine = cosine}, paint.colors, paint.glow, coverage).over(color, paint.absorbed);
    };
    return density > 0.0F && fog.cover.value > 0.0F && fog.extinction > 0.0F && crossed.length() > 0.0F ? fogged() : color;
}

#endif
