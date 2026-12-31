#pragma once

#include "data/parameters/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

CONSTANT float effect_billow_datum = 0.25F;
CONSTANT float effect_billow_widest = 0.85F;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(form) effect_billows {
    float turbulence PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Size of the largest billows") USUAL(0.1F, 2500.0F);
    float protrusion PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of a billow over its size") USUAL(0.0F, 0.7F);
    float roughness PARAMETER(parameter_unit_one, 0.5F, 2.0F, "Power of size that billow height follows. The surface dimension is 3 less this") USUAL(0.65F, 1.3F);
    float interface PARAMETER(parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Depth over which matter rises from the edge of a billow to 63 % of what stands inside") USUAL(0.01F, 50.0F);
} effect_billows;

static_assert(sizeof(effect_billows) == 16U && alignof(effect_billows) == 4U);

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Lobe {
    float height;
    float vigor;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename T>
static inline auto signed_draw(const T draw) -> T {
    return 2.0F * draw - 1.0F;
}

static inline auto lobes(const float3 point, const uint field) -> Lobe {
    constexpr float narrowest = 0.45F;
    const Lattice<3> lattice = lattice_at(point);
    constexpr uint4 x(0U, 1U, 0U, 1U);
    constexpr uint4 y(0U, 0U, 1U, 1U);
    const uint3 cell = as_type<uint3>(lattice.cell);
    const uint4 columns = shading_mixed_word(shading_mixed_word(cell_root(field) + cell.x + x) + cell.y + y);
    const auto plane = [&](const uint z) {
        const uint4 words = shading_mixed_word(columns + cell.z + z);
        const auto draw = [&](const int lane) { return unit_draws(cell_word(words, lane)); };
        const float4 radius = metal::mix(float4(narrowest), float4(effect_billow_widest), draw(3));
        const float4 up = draw(1);
        const auto squared = [&](const float4 offset, const float4 direction) {
            const float4 away = offset - (1.0F - radius) * signed_draw(direction);
            return away * away;
        };
        const float4 reach = squared(lattice.local.x - float4(x), draw(0)) + squared(lattice.local.y - float4(y), up) + squared(float4(lattice.local.z - float(z)), draw(2));
        const float4 height = radius * metal::saturate(1.0F - reach / (radius * radius));
        const float4 square = height * height;
        const float4 share = square * square * square;
        const float2 peaks = metal::max(height.xy, height.zw);
        return float3(metal::max(peaks.x, peaks.y), metal::dot(share, up), metal::dot(share, float4(1.0F)));
    };
    const float3 low = plane(0U);
    const float3 high = plane(1U);
    const float2 energy = low.yz + high.yz + float2(0.5F, 1.0F) * FLT_EPSILON;
    return {metal::max(low.x, high.x), energy.x / energy.y};
}

MEANING("Distance to a surface once billows of ever smaller size have risen on it. They cost a cell of lobes each, and only where they can reach") template <uint Octaves>
static inline auto billowed(const float3 point,
    const float distance,
    const float finest,
    const effect_billows billows,
    const uint seed,
    const float height,
    const float layer,
    const float refined = 0.0F,
    const float intermittency = 0.0F) -> float {
    constexpr metal::float3x3 turn(float3(0.80F, 0.36F, -0.48F), float3(0.0F, 0.80F, 0.60F), float3(0.60F, -0.48F, 0.64F));
    constexpr float buried = 3.0F;
    const float gain = metal::exp2(-billows.roughness) * (1.0F + 0.4F * refined);

    struct Octave {
        float3 at;
        float size;
        float height;
        float distance;
    };

    const auto risen = [&](const uint index, const Octave held) {
        const float3 at = turn * held.at;
        const Lobe lobe = lobes(at / held.size, seed + index);
        const float rise = frequency_clamp(finest / held.size) * held.height * (lobe.height - effect_billow_datum);
        return Octave{at, 0.5F * held.size, held.height * gain * (1.0F + intermittency * signed_draw(lobe.vigor)), held.distance - rise};
    };
    const auto open = [&](const Octave held) {
        return held.size > finest && held.distance < held.height + 2.0F * layer && held.distance > -held.height * effect_billow_datum / (1.0F - gain) - buried * layer;
    };
    return fold(Steps<Octaves>(), Octave{point, billows.turbulence, height, distance}, risen, open).distance;
}

#endif
