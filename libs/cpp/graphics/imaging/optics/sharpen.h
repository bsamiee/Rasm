#pragma once

#include "../../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Sharpen_parameters {
    rasm_metal_table_texture laplacian;
    rasm_metal_table_texture rise;
    float amount;
    float scale;
} Sharpen_parameters;

static_assert(sizeof(Sharpen_parameters) == 24U && alignof(Sharpen_parameters) == 8U);
