#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Foreground_estimate {
    float smoothness MEANING("Weight that keeps colors even where the matte is flat");
    float edge_weight MEANING("Added weight for each unit the matte changes between neighbors");
    uint32_t refined MEANING("0 on the coarsest level, which has no estimate to start from");
} Foreground_estimate;

static_assert(sizeof(Foreground_estimate) == 12U && alignof(Foreground_estimate) == 4U);
