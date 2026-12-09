#pragma once

#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/noise.h"
#include "metal/shaders/shared/projections.h"
#include "metal/shaders/shared/shader_types.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct FogLayer {
    ProjectionParameters Lens;
    NoiseSourceParameters Noise;
    packed_float3x2 Frame;
    SeedParameters Seed;
    float Start;
    float Attenuation;
    float Cutoff;
    float Variation;
} FogLayer;

typedef struct StarfieldLayer {
    NoiseSourceParameters Stars;
    NoiseSourceParameters Glint;
    NoiseSourceParameters Nebula;
    packed_float3x2 Frame;
    SeedParameters Seed;
    uint32_t StarColors;
    float StarScale;
    float StarRadius;
    float StarExposure;
    float Twinkle;
    float TwinklePhase;
    float NebulaDensity;
    float NebulaExposure;
} StarfieldLayer;
