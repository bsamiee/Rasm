#pragma once

#include "metal/shaders/shared/shader_types.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Reduction {
    ReductionMean,
    ReductionMinimum,
    ReductionMaximum,
} Reduction;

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
    float Uncovered;
    uint32_t Greatest;
    uint32_t Logarithmic;
    uint32_t Stored;
} LuminanceSamples;

typedef struct ColorSamples {
    SampleRegion Region;
    uint32_t Stored;
} ColorSamples;

typedef struct StatisticTexel {
    Reduction Reduced;
} StatisticTexel;

typedef struct MeteringSamples {
    SampleRegion Center;
    float Border;
    float Floor;
} MeteringSamples;

typedef struct ClippingSamples {
    float Level;
    uint32_t Above;
} ClippingSamples;

typedef struct LightingLevels {
    packed_float3 Weights;
    float Floor;
} LightingLevels;

typedef struct LightingGradients {
    uint32_t Steepest;
} LightingGradients;

typedef struct LightingBand {
    float Floor;
    int32_t Low;
    int32_t High;
    uint32_t Placed;
    uint32_t Lifted;
} LightingBand;

typedef struct HistogramParameters {
    packed_float3 Luminance;
    int32_t BinsPerStop;
    int32_t TopStop;
} HistogramParameters;

typedef struct WaveformParameters {
    int32_t Width;
    int32_t Height;
    packed_float3 Luminance;
} WaveformParameters;

typedef struct VectorscopeParameters {
    int32_t Width;
    int32_t Height;
    packed_float4x4 ToYpbpr;
    float Reach;
} VectorscopeParameters;

typedef struct ChromaticityParameters {
    int32_t Width;
    int32_t Height;
    packed_float4x4 ToXyz;
} ChromaticityParameters;

typedef struct ChartPatches {
    packed_float4x4 Homography;
    int32_t Columns;
    int32_t TapsAcross;
    int32_t TapsDown;
    packed_float2 Sides;
} ChartPatches;
