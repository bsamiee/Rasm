#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Extremum {
    float radius MEANING("Reach in steps along the axis. Above 0 takes the greatest value, below 0 the least, and a fraction blends the step it covers in part");
    int32_t across MEANING("Pixels one step moves right, 1, 0 or -1");
    int32_t down MEANING("Pixels one step moves down, 1 or 0");
} Extremum;

typedef struct Foreground_estimate {
    float smoothness MEANING("Weight that keeps colors even where the matte is flat");
    float edge_weight MEANING("Added weight for each unit the matte changes between neighbors");
    uint32_t refined MEANING("0 on the coarsest level, which has no estimate to start from");
} Foreground_estimate;

static_assert(sizeof(Extremum) == 12U && alignof(Extremum) == 4U);
static_assert(sizeof(Foreground_estimate) == 12U && alignof(Foreground_estimate) == 4U);
