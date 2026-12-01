#pragma once

#include <ShaderTypes.h>
#include <Transfers.h>

// --- [MODELS] --------------------------------------------------------------------------

typedef struct WhiteLevelTerms {
    float Value;
    TableTexture Statistic;
} WhiteLevelTerms;

typedef struct ToneCurveTerms {
    float PreserveHue;
} ToneCurveTerms;

typedef struct ToneCurveSigmoidTerms {
    ToneCurveTerms ToneCurve;
    float White;
    float Offset;
    float Exponent;
    float Skew;
    float MiddleGray;
} ToneCurveSigmoidTerms;

typedef struct ToneCurveSegmentedTerms {
    ToneCurveTerms ToneCurve;
    packed_float2 Toe;
    float Shoulder;
    float End;
    float Top;
    float Gamma;
    float White;
} ToneCurveSegmentedTerms;

typedef struct ToneCurveDragoTerms {
    ToneCurveTerms ToneCurve;
    float Bias;
    WhiteLevelTerms White;
    float Scale;
} ToneCurveDragoTerms;

typedef struct ToneCurveReinhardExtendedTerms {
    ToneCurveTerms ToneCurve;
    WhiteLevelTerms White;
} ToneCurveReinhardExtendedTerms;

typedef struct ToneCurveHableTerms {
    ToneCurveTerms ToneCurve;
    float A;
    float B;
    float C;
    float D;
    float E;
    float F;
    WhiteLevelTerms White;
} ToneCurveHableTerms;

typedef struct EetfTerms {
    float Source;
    float Peak;
    float Black;
    float KneeOffset;
    DynamicRangeTerms Signal;
} EetfTerms;

typedef struct PhotoreceptorTerms {
    float Intensity;
    uint32_t HasContrast;
    float Contrast;
    float Light;
    float Chromatic;
    packed_float3 Luminance;
    TableTexture LogMean;
    TableTexture LogMaximum;
    TableTexture LogMinimum;
    TableTexture MeanColor;
} PhotoreceptorTerms;

typedef struct FilmTerms {
    float PreExposure;
    packed_float3 PreFilter;
    packed_float3 Scale;
    packed_float3 Rotation;
    packed_float3 Multiplier;
    packed_float2 LogRange;
    packed_float2 Toe;
    packed_float2 Shoulder;
    float NegativeExposure;
    float NegativeDensity;
    packed_float3 Backlight;
    float PrintExposure;
    float PrintDensity;
    uint32_t HasBlackPoint;
    float BlackPoint;
    packed_float3 PostFilter;
    packed_float3 Weights;
    float MidtoneSaturation;
    packed_float2 MidtoneWindow;
    packed_float4x4 Extension;
    packed_float4x4 Back;
} FilmTerms;
