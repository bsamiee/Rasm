#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(light) effect_caustics {
    simd_float4 across MEANING("Half turns of four waves over a point to the right");
    simd_float4 down MEANING("The same over a point downward");
    simd_float4 phase MEANING("Half turns they have run");
    simd_float4 distance MEANING("Points by which each shifts what lies under it, over its waves in a half turn");
    float focusing PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Way light is moved over the way the picture is. Below one over the steepest bend, where light would cross");
    float turbulence PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Wavelengths by which noise moves the net") USUAL(0.0F, 1.0F);
    float dispersion PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share by which blue is moved farther than green, and red less. 0.02 for water") USUAL(0.0F, 0.1F);
    uint32_t seed;
} effect_caustics;

static_assert(sizeof(effect_caustics) == 80U && alignof(effect_caustics) == 16U && __builtin_offsetof(effect_caustics, focusing) == 64U);

#ifdef __METAL_VERSION__

struct Caustics {
    effect_caustics record;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        const float2 raw = at.site.centered();
        const float frequency = metal::max(metal::sqrt(metal::length_squared(record.across) + metal::length_squared(record.down)), FLT_MIN);
        const auto warped = [&] {
            const float2 tide(metal::cospi(record.phase.x), metal::sinpi(record.phase.y));
            const float2 place = 0.5F * raw * frequency + 0.25F * tide;
            return raw + float2(perlin_noise(place, branch(record.seed, 0U)), perlin_noise(place, branch(record.seed, 1U))) * (record.turbulence / frequency);
        };
        const auto lit = [&] {
            const float2 point = record.turbulence > 0.0F ? warped() : raw;
            const float4 reach = record.distance * sinc(0.5F * at.site.pixel * record.across) * sinc(0.5F * at.site.pixel * record.down);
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
            return at.site.shown(float4(seen.rgb * metal::fma(light - 1.0F, at.site.linear(at.site.colors[0]).rgb, 1.0F), seen.a));
        };
        return metal::any(record.distance > 0.0F) ? lit() : at.center();
    }
};

#endif
