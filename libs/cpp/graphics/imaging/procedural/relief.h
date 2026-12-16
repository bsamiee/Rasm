#pragma once

#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Surface_parameters {
    float scale;
    float time;
    metal_seed_parameters seed;
} Surface_parameters;

typedef struct Surface_raindrops_parameters {
    Surface_parameters surface;
    float density;
    float size;
    float variation;
    float softness;
    float lens;
    float trails;
    float direction;
    float fall;
} Surface_raindrops_parameters;

typedef struct Surface_frosted_parameters {
    Surface_parameters surface;
    metal_octaves_parameters octaves;
} Surface_frosted_parameters;

static_assert(sizeof(Surface_parameters) == 20U && alignof(Surface_parameters) == 4U);
static_assert(sizeof(Surface_raindrops_parameters) == 52U && alignof(Surface_raindrops_parameters) == 4U);
static_assert(sizeof(Surface_frosted_parameters) == 32U && alignof(Surface_frosted_parameters) == 4U);
