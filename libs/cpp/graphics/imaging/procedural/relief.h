#pragma once

#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"
#include "../../shading/sampling.h"
#include "../../shading/scatter.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Height_normals {
    packed_float2 texel_size;
    metal_wrap_mode_code across;
    metal_wrap_mode_code down;
} Height_normals;

typedef struct Surface_parameters {
    float scale;
    metal_seed_parameters seed;
} Surface_parameters;

typedef struct Surface_raindrops_parameters {
    metal_scatter_parameters elements;
    float variation;
    float softness;
    float lens;
    float trails;
    float direction;
    float length;
} Surface_raindrops_parameters;

typedef struct Surface_frosted_parameters {
    Surface_parameters surface;
    metal_octaves_parameters octaves;
} Surface_frosted_parameters;

static_assert(sizeof(Height_normals) == 16U && alignof(Height_normals) == 4U);
static_assert(sizeof(Surface_parameters) == 16U && alignof(Surface_parameters) == 4U);
static_assert(sizeof(Surface_raindrops_parameters) == 144U && alignof(Surface_raindrops_parameters) == 8U);
static_assert(sizeof(Surface_frosted_parameters) == 28U && alignof(Surface_frosted_parameters) == 4U);
