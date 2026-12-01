#pragma once

#include <Iris.h>
#include <Projections.h>
#include <ShaderTypes.h>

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

typedef struct LocalToneTerms {
    float Highlights;
    float Shadows;
    float Detail;
    int32_t Pitch;
    float MiddleGray;
} LocalToneTerms;

typedef struct KuwaharaQuadrantsTerms {
    int32_t Reach;
} KuwaharaQuadrantsTerms;

typedef struct KuwaharaSectorsTerms {
    float Radius;
    float Sharpness;
    float Eccentricity;
} KuwaharaSectorsTerms;

typedef struct EdgeResponseTerms {
    uint32_t Strongest;
    float Gain;
} EdgeResponseTerms;

typedef struct LinesTerms {
    float Width;
    float Floor;
} LinesTerms;

typedef struct OutlinesTerms {
    float Alignment;
    uint32_t First;
    float Pixels;
    uint32_t HasTaper;
    float Near;
    uint32_t HasWorld;
    float Meters;
    CameraTerms Camera;
} OutlinesTerms;

typedef struct OutlinesIdentityTerms {
    uint32_t First;
} OutlinesIdentityTerms;

typedef struct OutlinesCreaseTerms {
    uint32_t First;
    float Cosine;
} OutlinesCreaseTerms;

typedef struct OutlinesSilhouetteTerms {
    uint32_t First;
    float StepSquared;
} OutlinesSilhouetteTerms;

typedef struct SpreadBlock {
    int32_t Width;
    int32_t Height;
    int32_t Left;
    int32_t Top;
} SpreadBlock;

typedef struct SpreadVeilingTerms {
    float DegreesPerPixel;
    SpreadBlock Block;
} SpreadVeilingTerms;

typedef struct DiffractionIrisTerms {
    IrisTerms Iris;
    int32_t Side;
    TableTexture Rule;
} DiffractionIrisTerms;

typedef struct DiffractionLines {
    float Airy;
    float Circumradius;
    int32_t Grid;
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
