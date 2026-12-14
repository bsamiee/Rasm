#pragma once

#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Gradient_kind_code {
    gradient_kind_code_linear,
    gradient_kind_code_radial,
    gradient_kind_code_angular,
    gradient_kind_code_box,
} Gradient_kind_code;

typedef enum Grid_pattern_code {
    grid_pattern_code_lines,
    grid_pattern_code_checker,
    grid_pattern_code_brick,
} Grid_pattern_code;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Ramp_bins {
    rasm_metal_wave_profile_code profile;
    float offset;
} Ramp_bins;

typedef struct Ramp_gradient {
    rasm_metal_packed_float3x2 frame;
    packed_float2 extent;
    Gradient_kind_code kind;
} Ramp_gradient;

typedef struct Stripe_layer {
    rasm_metal_packed_float3x2 frame;
    packed_float2 bend;
    float wavelength;
    float start;
} Stripe_layer;

typedef struct Grid_layer {
    rasm_metal_packed_float3x2 frame;
    rasm_metal_seed_parameters seed;
    Grid_pattern_code pattern;
    float row_height;
    float brick_width;
    float offset;
    int32_t offset_frequency;
    float squash;
    int32_t squash_frequency;
    float mortar_size;
    float band;
} Grid_layer;

static_assert(sizeof(Ramp_bins) == 8U && alignof(Ramp_bins) == 4U);
static_assert(sizeof(Ramp_gradient) == 36U && alignof(Ramp_gradient) == 4U);
static_assert(sizeof(Stripe_layer) == 40U && alignof(Stripe_layer) == 4U);
static_assert(sizeof(Grid_layer) == 72U && alignof(Grid_layer) == 4U);
