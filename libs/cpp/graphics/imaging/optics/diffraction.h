#pragma once

#include "graphics/imaging/optics/maps.h"
#include "graphics/shading/aperture.h"
#include "graphics/shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Diffraction_iris_parameters {
    rasm_metal_iris_parameters iris;
    rasm_metal_table_texture rule;
} Diffraction_iris_parameters;

typedef struct Diffraction_lines {
    Spread_block block;
    rasm_metal_table_texture matching;
} Diffraction_lines;

typedef struct Spectral_gain {
    int32_t width;
    float exponent;
    float knee;
    float coverage;
} Spectral_gain;
