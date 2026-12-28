#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Extremum {
    float radius MEANING("Reach in steps along the axis. Above 0 takes the greatest value, below 0 the least, and a fraction blends the step it covers in part");
    int32_t across MEANING("Pixels one step moves right, 1, 0 or -1");
    int32_t down MEANING("Pixels one step moves down, 1 or 0");
} Extremum;

static_assert(sizeof(Extremum) == 12U && alignof(Extremum) == 4U);
