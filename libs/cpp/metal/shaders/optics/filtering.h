#pragma once

#include "metal/shaders/shared/iris.h"
#include "metal/shaders/shared/projections.h"
#include "metal/shaders/shared/shader_types.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct BloomDownsample {
    uint32_t Weighted;
} BloomDownsample;

typedef struct BloomMerge {
    float Fine;
    float Coarse;
} BloomMerge;

typedef struct GhostCopies {
    int32_t Pass;
    int32_t Iterations;
    float Modulation;
} GhostCopies;

typedef struct ToneStops {
    float Spacing;
    int32_t Slices;
} ToneStops;

typedef struct EdgeFold {
    uint32_t Strongest;
    uint32_t First;
} EdgeFold;

typedef struct EdgeSeeds {
    float Threshold;
} EdgeSeeds;

typedef struct OutlineDisparity {
    uint32_t Orthographic;
} OutlineDisparity;

typedef struct OutlineClaim {
    uint32_t First;
} OutlineClaim;

typedef struct JumpFlood {
    int32_t Step;
} JumpFlood;

typedef struct LocalToneParameters {
    float Highlights;
    float Shadows;
    float Detail;
    int32_t Pitch;
    float MiddleGray;
} LocalToneParameters;

typedef struct KuwaharaQuadrantsParameters {
    int32_t Reach;
} KuwaharaQuadrantsParameters;

typedef struct KuwaharaSectorsParameters {
    float Radius;
    float Sharpness;
    float Eccentricity;
} KuwaharaSectorsParameters;

typedef struct EdgeResponseParameters {
    uint32_t Strongest;
    float Gain;
} EdgeResponseParameters;

typedef struct LinesParameters {
    float Width;
    float Floor;
} LinesParameters;

typedef struct OutlinesParameters {
    float Alignment;
    uint32_t First;
    float Pixels;
    uint32_t HasTaper;
    float Near;
    uint32_t HasWorld;
    float Meters;
    CameraParameters Camera;
} OutlinesParameters;

typedef struct OutlinesIdentityParameters {
    uint32_t First;
} OutlinesIdentityParameters;

typedef struct OutlinesCreaseParameters {
    uint32_t First;
    float Cosine;
} OutlinesCreaseParameters;

typedef struct OutlinesSilhouetteParameters {
    uint32_t First;
    float StepSquared;
} OutlinesSilhouetteParameters;

typedef struct SpreadBlock {
    int32_t Width;
    int32_t Height;
    int32_t Left;
    int32_t Top;
} SpreadBlock;

typedef struct SpreadVeilingParameters {
    float DegreesPerPixel;
    SpreadBlock Block;
} SpreadVeilingParameters;

typedef struct DiffractionIrisParameters {
    IrisParameters Iris;
    int32_t Side;
    TableTexture Rule;
} DiffractionIrisParameters;

typedef struct DiffractionLines {
    float Airy;
    float Circumradius;
    SpreadBlock Block;
    TableTexture Matching;
} DiffractionLines;

typedef struct SpectralGain {
    int32_t Width;
    int32_t Height;
    float Exponent;
    float Scale;
    float Coverage;
} SpectralGain;
