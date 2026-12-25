#pragma once

#include "../../shading/primitives.h"

#ifdef __METAL_VERSION__
#include "../../shading/color.h"
#include "../../shading/hash.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { leak_lobe_limit = 255U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct metal_light_leak_parameters {
    float angle;
    float time;
    float exposure;
    uint32_t seed;
    float falloff;
    float spread;
    float drift;
    uint32_t lobes;
} metal_light_leak_parameters;

typedef struct Light_leak {
    packed_float3 color;
    metal_light_leak_parameters light;
} Light_leak;

static_assert(sizeof(metal_light_leak_parameters) == 32U && alignof(metal_light_leak_parameters) == 4U);
static_assert(sizeof(Light_leak) == 44U && alignof(Light_leak) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
static inline auto leaked_light(const float2 uv, const float aspect, const metal_light_leak_parameters record) -> float {
    constexpr float2 sway(0.2F, 0.6F);
    constexpr float2 steepness(3.0F, 9.0F);
    constexpr float2 narrowness(0.8F, 3.0F);
    constexpr float2 brightness(0.25F, 0.75F);
    const auto within = [](const float2 range, const float draw) { return metal::mix(range.x, range.y, draw); };
    const float2 turn = bearing(record.angle);
    const float2 point = ((uv - 0.5F) * float2(aspect, 1.0F)) * rotation(turn);
    const float support = 0.5F * metal::dot(metal::abs(turn), float2(aspect, 1.0F));
    const float from_edge = 0.5F + 0.5F * point.x / metal::max(support, FLT_MIN);
    const auto lobe = [&](const uint index, const float held) {
        const float3 style = unit_draws(pcg(uint3(record.seed, index, 0U)));
        const float oscillation = record.drift * metal::fast::sin(record.time * within(sway, style.z) + style.x * math_tau);
        const float2 delta(record.falloff * from_edge * within(steepness, style.y), record.spread * (point.y - (style.x - 0.5F) - oscillation) * within(narrowness, style.z));
        return held + metal::fast::exp(-metal::length_squared(delta)) * within(brightness, style.x);
    };
    return record.exposure > 0.0F ? fold(Steps<leak_lobe_limit>(record.lobes), 0.0F, lobe) * record.exposure : 0.0F;
}
#endif
