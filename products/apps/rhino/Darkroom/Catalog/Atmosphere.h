#pragma once

#include <Hash.h>
#include <Noise.h>
#include <Projections.h>
#include <ShaderTypes.h>

// --- [MODELS] --------------------------------------------------------------------------

typedef struct FogLayer {
    ProjectionTerms Lens;
    NoiseSourceTerms Noise;
    packed_float3x2 Frame;
    SeedTerms Seed;
    float Start;
    float Attenuation;
    float Cutoff;
    float Variation;
} FogLayer;

typedef struct StarfieldLayer {
    NoiseSourceTerms Stars;
    NoiseSourceTerms Glint;
    NoiseSourceTerms Nebula;
    packed_float3x2 Frame;
    SeedTerms Seed;
    uint32_t StarColors;
    float StarScale;
    float StarRadius;
    float StarExposure;
    float Twinkle;
    float TwinklePhase;
    float NebulaDensity;
    float NebulaExposure;
} StarfieldLayer;
