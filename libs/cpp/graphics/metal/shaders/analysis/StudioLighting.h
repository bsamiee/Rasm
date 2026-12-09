#pragma once

#include <ShaderTypes.h>

// --- [MODELS] --------------------------------------------------------------------------

typedef struct ReferenceScene {
    packed_float3 Tint;
    float Level;
    packed_float2 Gradient;
    float Rim;
    float Vignette;
    float Blinds;
    uint32_t Highlights;
} ReferenceScene;
