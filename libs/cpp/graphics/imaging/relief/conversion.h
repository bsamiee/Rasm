#pragma once

#include "graphics/imaging/relief/domain.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Height_normals {
    packed_float2 texel_size;
    metal_wrap_mode_code across;
    metal_wrap_mode_code down;
} Height_normals;

typedef struct Relief_statistics {
    float mean;
    float minimum;
    float maximum;
    float variance;
} Relief_statistics;

typedef struct Relief_level {
    uint32_t reduced MEANING("1 where the source already holds mean, least, most and variance. A texel measures at most 31 source texels a side and beyond that their middle alone, so chain levels.");
    uint32_t channel MEANING("Channel measured, 0 to 3");
} Relief_level;

typedef struct Relief_relaxation {
    float relaxation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the disagreement removed per pass") USUAL(0.6F, 0.9F);
    uint32_t passes PARAMETER(parameter_unit_one, 0, relief_steps, "Passes the heights take") USUAL(4, 16);
} Relief_relaxation;

static_assert(sizeof(Height_normals) == 16U && alignof(Height_normals) == 4U);
static_assert(sizeof(Relief_statistics) == 16U && alignof(Relief_statistics) == 4U);
static_assert(sizeof(Relief_level) == 8U && alignof(Relief_level) == 4U);
static_assert(sizeof(Relief_relaxation) == 8U && alignof(Relief_relaxation) == 4U);
