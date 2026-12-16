#pragma once

#include "../../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Sharpen_parameters {
    metal_table_texture laplacian;
    metal_table_texture rise;
    float amount;
    float scale;
} Sharpen_parameters;

static_assert(sizeof(Sharpen_parameters) == 24U && alignof(Sharpen_parameters) == 8U);
static_assert(__builtin_offsetof(Sharpen_parameters, rise) == 8U && __builtin_offsetof(Sharpen_parameters, amount) == 16U);
