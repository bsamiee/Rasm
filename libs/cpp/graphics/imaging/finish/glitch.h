#pragma once

#include "../../shading/hash.h"
#include "../../shading/primitives.h"
#include "../../shading/varying.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Glitch_offsets {
    metal_varying_parameters density;
    packed_float2 block;
    packed_float2 shift;
    float jitter;
    float tear;
    float tear_period;
    metal_seed_parameters seed;
} Glitch_offsets;

typedef struct Glitch_corruption {
    metal_varying_parameters density;
    packed_float2 block;
    float luma;
    float chroma;
    metal_seed_parameters seed;
    uint32_t pad;
} Glitch_corruption;

static_assert(sizeof(Glitch_offsets) == 56U && alignof(Glitch_offsets) == 8U);
static_assert(sizeof(Glitch_corruption) == 48U && alignof(Glitch_corruption) == 8U);
