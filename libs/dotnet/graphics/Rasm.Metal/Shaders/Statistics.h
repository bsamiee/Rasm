#pragma once

#include <Projections.h>
#include <ShaderTypes.h>

// --- [MODELS] --------------------------------------------------------------------------

typedef struct SampleRegion {
    int32_t Left;
    int32_t Top;
    int32_t Right;
    int32_t Bottom;
} SampleRegion;

typedef struct LuminanceSamples {
    packed_float3 Weights;
    SampleRegion Region;
    float Floor;
    uint32_t Greatest;
    uint32_t Logarithmic;
    uint32_t Stored;
} LuminanceSamples;

typedef struct ColorSamples {
    SampleRegion Region;
    uint32_t Stored;
} ColorSamples;

typedef struct MeteringSamples {
    SampleRegion Center;
    float Border;
    float Floor;
} MeteringSamples;

typedef struct ClippingSamples {
    float Level;
    uint32_t Above;
} ClippingSamples;

typedef struct PaletteLabels {
    int32_t Count;
} PaletteLabels;

typedef struct LightingLevels {
    packed_float3 Weights;
    SampleRegion Region;
    float Floor;
} LightingLevels;

typedef struct LightingGradients {
    LightingLevels Levels;
    uint32_t Steepest;
} LightingGradients;

typedef struct LightingBand {
    LightingLevels Levels;
    int32_t Low;
    int32_t High;
    uint32_t Placed;
    uint32_t Lifted;
} LightingBand;

typedef struct HistogramTerms {
    int32_t Width;
    int32_t Height;
    packed_float3 Luminance;
    int32_t BinsPerStop;
    int32_t TopStop;
} HistogramTerms;

typedef struct WaveformTerms {
    int32_t Width;
    int32_t Height;
    packed_float3 Luminance;
} WaveformTerms;

typedef struct VectorscopeTerms {
    int32_t Width;
    int32_t Height;
    packed_float4x4 ToYpbpr;
    float Reach;
} VectorscopeTerms;

typedef struct ChromaticityTerms {
    int32_t Width;
    int32_t Height;
    packed_float4x4 ToXyz;
} ChromaticityTerms;

typedef struct PatchesTerms {
    packed_float4x4 Homography;
    int32_t Columns;
    int32_t Rows;
    int32_t TapsAcross;
    int32_t TapsDown;
    packed_float2 Sides;
} PatchesTerms;

typedef struct PatchesLatLongTerms {
    PatchesTerms Patches;
    packed_quaternion Rotation;
    ProjectionTerms Lens;
} PatchesLatLongTerms;
