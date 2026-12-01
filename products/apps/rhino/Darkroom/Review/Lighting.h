#pragma once

#include <ShaderTypes.h>

// --- [MODELS] --------------------------------------------------------------------------

typedef struct ReferenceScene {
    packed_float3 Tint;
    float Base;
    packed_float2 Gradient;
    float Rim;
    float Vignette;
    float Stripes;
    uint32_t Blobs;
} ReferenceScene;
