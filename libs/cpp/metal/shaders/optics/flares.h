#pragma once

#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/iris.h"
#include "metal/shaders/shared/noise.h"
#include "metal/shaders/shared/projections.h"
#include "metal/shaders/shared/shader_types.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct AnchorParameters {
    CameraParameters Camera;
    packed_float4 Target;
    packed_float2 Position;
    uint32_t Projected;
} AnchorParameters;

typedef struct FlareLayer {
    AnchorParameters Anchor;
    NoiseSourceParameters Streaks;
    IrisParameters Iris;
    SeedParameters Field;
    SeedParameters Draws;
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
} FlareLayer;

typedef struct FlareOcclusion {
    AnchorParameters Anchor;
    float Radius;
} FlareOcclusion;

typedef struct RayOcclusion {
    AnchorParameters Anchor;
} RayOcclusion;

typedef struct RayMarch {
    AnchorParameters Anchor;
    SeedParameters Seed;
    float Reach;
    float Jitter;
    float Gain;
} RayMarch;
