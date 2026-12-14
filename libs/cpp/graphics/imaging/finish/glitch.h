#pragma once

#include "../../shading/hash.h"
#include "../../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Glitch_offsets {
    packed_float2 block;
    packed_float2 shift;
    float jitter;
    float density;
    float tear;
    float tear_period;
    rasm_metal_seed_parameters seed;
} Glitch_offsets;

typedef struct Glitch_corruption {
    packed_float2 block;
    float density;
    float luma;
    float chroma;
    rasm_metal_seed_parameters seed;
} Glitch_corruption;

static_assert(sizeof(Glitch_offsets) == 44U && alignof(Glitch_offsets) == 4U);
static_assert(sizeof(Glitch_corruption) == 32U && alignof(Glitch_corruption) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto glitch_cell(const float2 offset, const float2 block) -> int4 { return int4(int2(metal::floor(offset / block)), 0, 0); }

inline auto glitch_offset_streams(const rasm_metal_seed_parameters seed) -> uint3 {
    const uint field = seeded(seed);
    return uint3(branch(field, 1U), hashed(int4(0), branch(field, 3U)).xy);
}

inline auto glitch_offset_applied(const float2 offset, const Glitch_offsets parameters, const uint3 fields) -> float4 {
    const float2 draw = unit_draws(fields.yz);
    const float3 block = unit_draws(glitch_cell(offset, float2(parameters.block)), fields.x).xyz;
    const float2 moved = metal::select(float2(0.0F), float2(parameters.shift) * (2.0F * block.yz - 1.0F), block.x < parameters.density);
    const float turns = offset.y / parameters.tear_period + draw.x;
    const float2 shift = -moved - float2(parameters.tear * (turns - metal::floor(turns) - 0.5F), 0.0F);
    const float coverage = 1.0F - parameters.jitter + parameters.jitter * (2.0F * draw.y - 1.0F);
    return float4(shift, coverage, 1.0F);
}
#endif
