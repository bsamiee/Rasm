#pragma once

#include "../../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Reference_scene {
    packed_float3 tint;
    float level;
    packed_float2 gradient;
    float rim;
    float vignette;
    float blinds;
} Reference_scene;

static_assert(sizeof(Reference_scene) == 36U && alignof(Reference_scene) == 4U);
