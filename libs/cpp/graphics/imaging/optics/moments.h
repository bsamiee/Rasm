#pragma once

#include "../../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Box_moments_parameters {
    int32_t reach;
    int32_t across;
    int32_t down;
    uint32_t square_values;
} Box_moments_parameters;

static_assert(sizeof(Box_moments_parameters) == 16U && alignof(Box_moments_parameters) == 4U);
static_assert(__builtin_offsetof(Box_moments_parameters, reach) == 0U && __builtin_offsetof(Box_moments_parameters, square_values) == 12U);
