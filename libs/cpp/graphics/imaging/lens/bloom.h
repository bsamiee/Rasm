#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Bright_pass_parameters {
    float threshold MEANING("Light at which a highlight starts to spread");
    float knee MEANING("Light around the threshold over which it eases in");
} Bright_pass_parameters;

typedef struct Bloom_downsample {
    uint32_t weighted MEANING("1 holds back single bright pixels, which would flicker");
} Bloom_downsample;

typedef struct Bloom_merge {
    float weight PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the wider level in the sum");
    packed_float3 tint;
} Bloom_merge;

typedef struct Ghost_copies {
    int32_t count MEANING("Reflections between pairs of faces");
    float first MEANING("Size of the first image over that of the picture, below 0 upside down");
    float last MEANING("Size of the last image over that of the picture");
    float modulation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its two other colors the coating of each pair takes");
    float shift MEANING("Growth of red against blue in the image, as a share");
} Ghost_copies;

static_assert(sizeof(Bright_pass_parameters) == 8U && alignof(Bright_pass_parameters) == 4U);
static_assert(sizeof(Bloom_downsample) == 4U && alignof(Bloom_downsample) == 4U);
static_assert(sizeof(Bloom_merge) == 16U && alignof(Bloom_merge) == 4U);
static_assert(sizeof(Ghost_copies) == 20U && alignof(Ghost_copies) == 4U);
