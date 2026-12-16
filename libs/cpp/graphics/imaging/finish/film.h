#pragma once

#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/scatter.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Mark_parameters {
    float likelihood;
    float white;
    rasm_metal_seed_parameters seed;
} Mark_parameters;

typedef struct Spot_parameters {
    rasm_metal_scatter_parameters elements;
    Mark_parameters mark;
    float softness;
} Spot_parameters;

typedef struct Damage_marks {
    Spot_parameters specks;
    Spot_parameters dirt;
    Spot_parameters blotches;
    Mark_parameters scratches;
    float scratch_count;
    float scratch_width;
    float scratch_drift;
    Mark_parameters hairs;
    float hair_share;
    float hair_width;
    float hair_length;
    float hair_curl;
    float hair_drift;
    rasm_metal_octaves_parameters strand_octaves;
    rasm_metal_octaves_parameters site_octaves;
    float site_exponent;
    float site_randomness;
} Damage_marks;

typedef struct Flicker_gain {
    float depth;
    float position;
    rasm_metal_octaves_parameters octaves;
    rasm_metal_seed_parameters seed;
} Flicker_gain;

static_assert(sizeof(Mark_parameters) == 20U && alignof(Mark_parameters) == 4U);
static_assert(sizeof(Spot_parameters) == 136U && alignof(Spot_parameters) == 8U);
static_assert(sizeof(Damage_marks) == 512U && alignof(Damage_marks) == 8U);
static_assert(sizeof(Flicker_gain) == 32U && alignof(Flicker_gain) == 4U);
