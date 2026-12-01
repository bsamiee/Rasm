#pragma once

#include <Hash.h>
#include <Iris.h>
#include <Noise.h>
#include <Projections.h>
#include <ShaderTypes.h>

// --- [MODELS] --------------------------------------------------------------------------

typedef struct AnchorTerms {
    CameraTerms Camera;
    packed_float4 Target;
    packed_float2 Position;
    uint32_t Projected;
} AnchorTerms;

typedef struct FlareTerms {
    AnchorTerms Anchor;
    NoiseSourceTerms Streaks;
    IrisTerms Iris;
    SeedTerms Field;
    SeedTerms Draws;
    packed_float3x2 Frame;
    float HotspotGain;
    float HotspotSize;
    float HotspotBand;
    float StarburstGain;
    float StarburstLength;
    float StarburstDensity;
    float StarburstSharpness;
    float Shimmer;
    float BarGain;
    float BarLength;
    float BarThickness;
    float BarAngle;
    float RingGain;
    float RingRadius;
    float RingWidth;
    float RingBand;
    float RingMagnification;
    float GhostGain;
    float GhostSize;
    float GhostFirst;
    float GhostLast;
    float GhostVariation;
    float GhostSoftness;
    int32_t GhostCount;
    float Fringe;
} FlareTerms;

typedef struct FlareOcclusion {
    AnchorTerms Anchor;
    float Radius;
} FlareOcclusion;

typedef struct RayOcclusion {
    AnchorTerms Anchor;
} RayOcclusion;

typedef struct RayMarch {
    AnchorTerms Anchor;
    SeedTerms Seed;
    float Reach;
    float Jitter;
    float Gain;
} RayMarch;
