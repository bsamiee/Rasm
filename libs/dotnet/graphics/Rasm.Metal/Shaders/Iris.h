#pragma once

#include <ShaderTypes.h>

// --- [MODELS] --------------------------------------------------------------------------

typedef struct IrisTerms {
    int32_t Blades;
    float Rotation;
    float Roundness;
    float Obstruction;
    float Squeeze;
    float Circumradius;
} IrisTerms;

typedef struct BokehGatherTerms {
    IrisTerms Iris;
    float Fringe;
} BokehGatherTerms;

typedef struct SpreadBokehTerms {
    IrisTerms Iris;
    float Fringe;
    packed_float4 Radii;
} SpreadBokehTerms;
