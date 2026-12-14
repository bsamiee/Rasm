#pragma once

#include "../../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Matte_parameters {
    rasm_metal_table_texture table;
} Matte_parameters;

static_assert(sizeof(Matte_parameters) == 8U && alignof(Matte_parameters) == 8U);
