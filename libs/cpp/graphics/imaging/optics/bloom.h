#pragma once

#include "../../shading/primitives.h"
#include "maps.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Bloom_downsample {
    uint32_t weighted;
} Bloom_downsample;

typedef struct Bloom_merge {
    float fine;
    float coarse;
} Bloom_merge;

typedef struct Ghost_copies {
    int32_t pass;
    int32_t iterations;
    float modulation;
} Ghost_copies;

typedef struct Spread_veiling_parameters {
    float degrees_per_pixel;
    Spread_block block;
} Spread_veiling_parameters;

typedef struct Bright_pass_parameters {
    float threshold;
    float knee;
} Bright_pass_parameters;

static_assert(sizeof(Spread_veiling_parameters) == 20U && alignof(Spread_veiling_parameters) == 4U);
