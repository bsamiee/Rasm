#pragma once

#include "air.h"
#include "graphics/imaging/patterns/density.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_sky_most_fogs = 8, effect_sky_most_fog_samples = 64 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(light) effect_sky_fog {
    imaging_density_transfer paint MEANING("How thickness turns to color, and the glow around the sun. An extinction below 0 and a full share of the light behind lay it over a picture like a veil. "
                                           "The plan names its two textures");
#ifdef __METAL_VERSION__
    const device void* fields;
#else
    const void* _Nullable fields
        MEANING("Chain of what the extinction follows, as field_graph_lower writes it for this record, so fog lies in banks, clearings and billows. Its places are meters from the origin of the fog, "
                "y up, and shares of the picture drawn, whole or a piece, for a field of the frame. Null for even fog");
#endif
    packed_float3 travel MEANING("Meters from the ground under the eye to the origin of the fog, which wind and a moving camera change");
    packed_float3 toward MEANING("Unit direction toward the light it glows around, y up");
    float extinction PARAMETER(parameter_unit_per_meter, 0.0F, __FLT_MAX__, "Light lost along a meter where it is densest. 3.912 over the distance at which a dark hill fades") USUAL(1.0e-4F, 0.05F);
    float height PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Height above that ground up to which it is full, or the middle of a layer. Infinite for even fog");
    float thickness PARAMETER(parameter_unit_meter, 0.1F, INFINITY, "Rise over which it thins") USUAL(5.0F, 2000.0F);
    effect_sky_profile profile;
    float start PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance from the eye at which it begins");
    float cutoff PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance from the eye beyond which there is none, 0 for no end");
    uint32_t samples PARAMETER(parameter_unit_one, 1, effect_sky_most_fog_samples, "Places along a ray where the fields are read") USUAL(6, 16) SUBJECT(quality);
    uint32_t colors MEANING("Number of its colors by thickness among the textures the caller gives, counted from 1");
    uint32_t glow MEANING("Number of its light by thickness there, 0 to keep the color");
    uint32_t pictures MEANING("Number of the first picture its fields read there. The others follow it");
    float time SUPPLIED("Time of the scene");
    uint32_t reserved;
} effect_sky_fog;

static_assert(sizeof(effect_sky_fog) == 152U && alignof(effect_sky_fog) == 8U && __builtin_offsetof(effect_sky_fog, fields) == 72U && __builtin_offsetof(effect_sky_fog, extinction) == 104U);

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

struct Fog_sight {
    Ray ray;
    Ray beside MEANING("The way through the next pixel");
    Ray below MEANING("The way through the one under it");

    auto at(const float distance) const -> float3 { return metal::fma(float3(distance), ray.direction, ray.origin); }

    auto step(const Ray next, const float distance) const -> float3 { return metal::fma(float3(distance), next.direction - ray.direction, next.origin - ray.origin); }

    auto location(const float distance, const float3 origin) const -> Surface_location { return {at(distance) - origin, step(beside, distance), step(below, distance)}; }
};

struct Fog_fields {
    Field_textures textures;
    float2 uv;

    auto extent() const -> float2 { return textures.extent(); }

    auto picture(const uint slot) const -> Texture_picture { return textures.picture(slot); }

    auto placed(const Field_site at, const field_basis basis) const -> Field_site {
        const Surface_location seen{float3(uv * extent(), 0.0F), float3(1.0F, 0.0F, 0.0F), float3(0.0F, 1.0F, 0.0F)};
        return basis == field_basis_frame || basis == field_basis_side ? textures.placed(Field_site(seen, at.time, at.shutter), basis) : at;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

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
    const float near = metal::min(dense.length(), opaque * scale);
    const float opening = near < dense.length() ? 0.5F : 1.0F;
    const Steps<effect_sky_most_fog_samples> steps(fog.samples);
    const auto place = [&](const float at) {
        const float opened = scale * expm1(metal::min(at / opening, 1.0F) * log1p(near / scale));
        return dense.first + (at > opening ? near * metal::powr(dense.length() / near, (at - opening) / (1.0F - opening)) : opened);
    };
    return fold(steps, Reached{0.0F, crossed.first}, [&](const uint index, const Reached held) {
        const float last = index + 1U < steps.count ? place(float(index + 1U) / float(steps.count)) : crossed.last;
        const float taken = fog_depth(fog, ray, {held.edge, last});
        return Reached{taken > 0.0F ? metal::fma(taken, share(place((float(index) + 0.5F) / float(steps.count))), held.depth) : held.depth, last};
    }).depth;
}

[[gnu::always_inline]] static inline auto fog_over(
    const float4 color, const Fog_sight sight, const float distance, const Fog_fields host, const device uchar* const fields, const constant effect_sky_fog& fog) -> float4 {
    constexpr float farthest = 1.0e7F;
    const shading::Ray_interval crossed{fog.start, metal::min(distance, fog.cutoff > 0.0F ? fog.cutoff : farthest)};
    const auto share = [&](const float place) {
        const Field_site here(sight.location(place, float3(fog.travel)), fog.time);
        const float extinction = fields_followed(fields, shared_fields(fields_form), here, host, float(fog.extinction), field_reach_texel, uint(__builtin_offsetof(effect_sky_fog, extinction)));
        return metal::max(extinction, 0.0F) / fog.extinction;
    };
    const auto fogged = [&] {
        const Fog_ray ray = Fog_ray::along(sight.ray);
        const float coverage = -expm1(-(fields_form == uint(field_chain_form_none) ? fog_depth(fog, ray, crossed) : uneven_fog_depth(fog, ray, crossed, share)));
        const float cosine = metal::clamp(metal::dot(sight.ray.direction, float3(fog.toward)), -1.0F, 1.0F);
        const imaging_density_transfer paint = fog.paint;
        return paint(Density_tone{.density = coverage, .cosine = cosine}, paint.colors, paint.glow, coverage).over(color, paint.absorbed);
    };
    return fog.extinction > 0.0F && crossed.length() > 0.0F ? fogged() : color;
}

#endif
