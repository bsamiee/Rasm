#pragma once

#include <Hash.h>
#include <ShaderTypes.h>

// --- [MODELS] --------------------------------------------------------------------------

typedef struct GlitchOffsets {
    packed_float2 Block;
    packed_float2 Shift;
    float Jitter;
    float Density;
    float Tear;
    float TearPeriod;
    SeedParameters Seed;
} GlitchOffsets;

typedef struct GlitchCorruption {
    packed_float2 Block;
    float Density;
    float Luma;
    float Chroma;
    SeedParameters Seed;
} GlitchCorruption;
