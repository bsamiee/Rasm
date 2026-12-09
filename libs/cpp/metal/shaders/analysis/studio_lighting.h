#pragma once

#include "metal/shaders/shared/shader_types.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Reference_scene {
    packed_float3 tint;
    float level;
    packed_float2 gradient;
    float rim;
    float vignette;
    float blinds;
    uint32_t highlights;
} Reference_scene;
