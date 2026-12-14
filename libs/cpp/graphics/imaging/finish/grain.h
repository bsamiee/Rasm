#pragma once

#include "../../shading/hash.h"
#include "../../shading/primitives.h"

#ifdef __METAL_VERSION__
#include "../../shading/color.h"
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Photon_noise_parameters {
    float shot;
    float read;
    packed_float4 mix;
    packed_float3 luminance;
    rasm_metal_seed_parameters seed;
} Photon_noise_parameters;

typedef struct Grain_parameters {
    rasm_metal_table_texture draws;
    packed_float4 mix;
    float bias;
    packed_float3 luminance;
    float shadows;
    float midtones;
    float highlights;
    packed_float2 slopes;
    float onset;
} Grain_parameters;

static_assert(sizeof(Photon_noise_parameters) == 48U && alignof(Photon_noise_parameters) == 4U);
static_assert(sizeof(Grain_parameters) == 64U && alignof(Grain_parameters) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto photon_noise_applied(const float4 color, const uint2 position, const Photon_noise_parameters parameters) -> float4 {
    const float4 straight = unpremultiply_translucent(color);
    const float4 levels = float4(straight.rgb, metal::dot(float3(parameters.luminance), straight.rgb));
    const float4 draws = float4(parameters.mix) * normal_draws(int4(int2(position), 0, 0), seeded(parameters.seed));
    const float4 noise = draws * metal::fast::sqrt(parameters.shot * metal::max(levels, 0.0F) + parameters.read);
    return premultiply_translucent(float4(straight.rgb + noise.xyz + noise.w, straight.a));
}

inline auto grain_applied(const float4 color, const uint2 position, const Grain_parameters parameters) -> float4 {
    const float level = metal::max(metal::dot(float3(parameters.luminance), unpremultiply_translucent(color).rgb), 0.0F);
    const float2 passed = metal::smoothstep(0.0F, 1.0F, (level - float2(0.0F, parameters.onset)) * float2(parameters.slopes));
    const float weight = parameters.shadows * (1.0F - passed.x) + parameters.midtones * (passed.x - passed.y) + parameters.highlights * passed.y;
    const float4 exponents = float4(parameters.mix) * parameters.draws.read(position);
    const float3 gain = metal::mix(float3(1.0F), metal::fast::exp(exponents.xyz + (exponents.w - parameters.bias)), weight);
    return float4(color.rgb * gain, color.a);
}
#endif
