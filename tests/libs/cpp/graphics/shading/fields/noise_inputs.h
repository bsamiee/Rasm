#pragma once

#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { shading_pattern_taps = 16 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ENUMERATIONS]

typedef enum shading_pattern_case : uint32_t {
    shading_pattern_case_gradient,
    shading_pattern_case_gradient_volume,
    shading_pattern_case_octaves,
    shading_pattern_case_eroded,
    shading_pattern_case_ridged,
    shading_pattern_case_wavelets,
    shading_pattern_case_phasor,
    shading_pattern_case_threshold,
    shading_pattern_case_distance,
    shading_pattern_case_border,
    shading_pattern_case_triangular_border
} shading_pattern_case;

typedef enum shading_dual_case : uint32_t {
    shading_dual_case_product,
    shading_dual_case_quotient,
    shading_dual_case_mix,
    shading_dual_case_ordered,
    shading_dual_case_distance,
    shading_dual_case_square,
    shading_dual_case_root,
    shading_dual_case_exponential,
    shading_dual_case_logarithm,
    shading_dual_case_power,
    shading_dual_case_cosine,
    shading_dual_case_step,
    shading_dual_case_turn,
    shading_dual_case_composed,
    shading_dual_case_along
} shading_dual_case;

// --- [STRUCTURES]

typedef struct shading_pattern_sample {
    float value;
    float variance;
    packed_float2 slope;
    packed_float2 difference;
    packed_float2 seen_slope;
    float slope_variance;
    float tiled;
    float shifted;
} shading_pattern_sample;

typedef struct shading_dual {
    float value;
    packed_float2 slope;
    packed_float3 curvature;
    float variance;
    float slope_variance;
} shading_dual;

typedef struct shading_cell_sample {
    uint32_t identity;
    uint32_t shifted;
    packed_float2 site;
} shading_cell_sample;

static_assert(sizeof(shading_pattern_sample) == 44U && alignof(shading_pattern_sample) == 4U);
static_assert(sizeof(shading_dual) == 32U && alignof(shading_dual) == 4U);
static_assert(sizeof(shading_cell_sample) == 16U && alignof(shading_cell_sample) == 4U);
