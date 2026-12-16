#pragma once

#include "../../shading/aperture.h"
#include "../../shading/primitives.h"
#include "bloom.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Diffraction_iris_parameters {
    metal_iris_parameters iris;
    metal_table_texture rule;
} Diffraction_iris_parameters;

typedef struct Diffraction_lines {
    Spread_block block;
    metal_table_texture matching;
} Diffraction_lines;

typedef struct Spectral_gain {
    int32_t width;
    float exponent;
    float knee;
    float coverage;
} Spectral_gain;

static_assert(sizeof(Diffraction_iris_parameters) == 32U && alignof(Diffraction_iris_parameters) == 8U);
static_assert(sizeof(Diffraction_lines) == 24U && alignof(Diffraction_lines) == 8U);
static_assert(sizeof(Spectral_gain) == 16U && alignof(Spectral_gain) == 4U);
static_assert(__builtin_offsetof(Diffraction_iris_parameters, rule) == 24U && __builtin_offsetof(Diffraction_lines, matching) == 16U);
