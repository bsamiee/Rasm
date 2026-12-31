#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/spaces.h"

#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#else
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(light) effect_caustics {
    simd_float4 across MEANING("Half turns of four waves over a point to the right");
    simd_float4 down MEANING("The same over a point downward");
    simd_float4 phase MEANING("Half turns they have run");
    simd_float4 distance MEANING("Points by which each shifts what lies under it, over its waves in a half turn");
    float focusing PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Way light is moved over the way the picture is. Below one over the steepest bend, where light would cross");
    float turbulence PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Wavelengths by which noise moves the net") USUAL(0.0F, 1.0F);
    float dispersion PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share by which blue is moved farther than green, and red less. 0.01 for water") USUAL(0.0F, 0.1F);
    uint32_t seed;
} effect_caustics;

static_assert(sizeof(effect_caustics) == 80U && alignof(effect_caustics) == 16U && __builtin_offsetof(effect_caustics, focusing) == 64U);

#ifndef __METAL_VERSION__

typedef struct SUBJECT(light) effect_light_net {
    float lines PARAMETER(parameter_unit_one, 0.0F, 1024.0F, "Bright lines across the short side of the picture") USUAL(2.0F, 16.0F);
    float gain PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Light of the lines over that around them, less 1") USUAL(0.0F, 1.0F);
    float bending PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Farthest the water moves what lies under it, over the short side") USUAL(0.0F, 0.02F);
    float speed PARAMETER(parameter_unit_radian_per_second, -1024.0F, 1024.0F, "Way the widest wave runs, a whole turn from one crest to the next") USUAL(0.0F, 3.0F) SUBJECT(motion);
    float heading PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction that wave runs in, from the right toward the bottom") USUAL(-3.1415927F, 3.1415927F) SUBJECT(motion);
    float turbulence PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Wavelengths by which the lines wander") USUAL(0.0F, 1.0F) SUBJECT(variation);
    float dispersion PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share by which blue is bent farther than green, and red less. 0.01 for water") USUAL(0.0F, 0.1F);
    packed_float3 tint TINT("Color of the light in the lines");
    uint32_t seed SEED("Draw of the waves and of how the lines wander");
} effect_light_net;

typedef struct effect_light_net_scene {
    effect_light_net net;
    shading_color_encoding encoding MEANING("How both pictures are stored");
    double seconds MEANING("Time of the picture");
    packed_float4 margin MEANING("Pixels the whole picture runs on past the part drawn: left, top, right and bottom, below 0");
} effect_light_net_scene;

typedef enum __attribute__((enum_extensibility(closed))) effect_light_net_role : uint32_t {
    effect_light_net_role_picture MEANING("What lies under the water, in the net of its light"),
    effect_light_net_role_scene MEANING("What lies under the water, which the caller gives")
} effect_light_net_role;

static_assert(sizeof(effect_light_net) == 44U && alignof(effect_light_net) == 4U && __builtin_offsetof(effect_light_net, tint) == 28U);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Draws the net of light that waves throw on the ground under them, over a picture of that ground") size_t effect_light_net_plan(
    const effect_light_net_scene* _Nonnull scene, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const thread effect_caustics& record, const Layer_site<Layer> at) -> float4 {
    const float2 raw = at.site.centered();
    const float frequency = metal::max(metal::sqrt(metal::length_squared(record.across) + metal::length_squared(record.down)), FLT_MIN);
    const auto warped = [&] {
        const float2 tide(metal::cospi(record.phase.x), metal::sinpi(record.phase.y));
        const float2 place = 0.5F * raw * frequency + 0.25F * tide;
        return raw + float2(perlin_noise(place, branch(record.seed, 0U)), perlin_noise(place, branch(record.seed, 1U))) * (record.turbulence / frequency);
    };
    const auto lit = [&] {
        const float2 point = record.turbulence > 0.0F ? warped() : raw;
        const float4 reach = record.distance * sinc(0.5F * at.site.pitch.x * record.across) * sinc(0.5F * at.site.pitch.y * record.down);
        const metal::float3x4 bends(record.across * record.across, record.down * record.down, record.across * record.down);
        const auto turned = [&](const float2 place) { return record.across * place.x + record.down * place.y + record.phase; };
        const auto moved = [&](const float2 place) {
            const float4 slopes = reach * metal::sinpi(turned(place));
            return float2(metal::dot(record.across, slopes), metal::dot(record.down, slopes));
        };
        const auto gathered = [&](const float bent) {
            const float strength = record.focusing * (1.0F + bent);
            const float2 source = fold(Steps<4U>(), point, [&](const uint, const float2 held) { return point - strength * moved(held); });
            const float3 curvature = (M_PI_F * strength) * ((reach * metal::cospi(turned(source))) * bends);
            return 1.0F / metal::max((1.0F + curvature.x) * (1.0F + curvature.y) - curvature.z * curvature.z, FLT_EPSILON);
        };
        const float even = gathered(0.0F);
        const float3 light = record.dispersion != 0.0F ? float3(gathered(-record.dispersion), even, gathered(record.dispersion)) : float3(even);
        const float4 seen = at.clamped_linear()(at.site.position + moved(point));
        return at.site.shown(float4(seen.rgb * metal::fma(light - 1.0F, at.site.light(0U).rgb, 1.0F), seen.a));
    };
    return metal::any(record.distance > 0.0F) ? lit() : at.center();
}

#endif
