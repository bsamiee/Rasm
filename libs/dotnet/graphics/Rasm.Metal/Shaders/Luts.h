#pragma once

#include <ShaderTypes.h>

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum LutInterpolationCode {
    LutInterpolationCodeTrilinear,
    LutInterpolationCodeTetrahedral,
} LutInterpolationCode;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct CubeTerms {
    LutInterpolationCode Interpolation;
    uint32_t Size;
    packed_float3 DomainMinimum;
    packed_float3 DomainMaximum;
    TableTexture Lattice;
} CubeTerms;

typedef struct MonotonicSpanTerms {
    uint32_t Rising;
    int32_t Start;
    int32_t End;
} MonotonicSpanTerms;

typedef struct ChannelCurveTerms {
    packed_float3 DomainMinimum;
    packed_float3 DomainMaximum;
    uint32_t Length;
    uint32_t HalfDomain;
    uint32_t HueAdjust;
    uint32_t Inverted;
    MonotonicSpanTerms Red;
    MonotonicSpanTerms Green;
    MonotonicSpanTerms Blue;
    TableTexture Table;
} ChannelCurveTerms;

typedef struct AffineTerms {
    packed_float4x4 Matrix;
} AffineTerms;

typedef struct RangeTerms {
    uint32_t HasMinimum;
    packed_float2 Minimum;
    uint32_t HasMaximum;
    packed_float2 Maximum;
    uint32_t Clamps;
} RangeTerms;

typedef struct CdlTerms {
    uint32_t Forward;
    uint32_t Clamps;
    packed_float3 Slope;
    packed_float3 Offset;
    packed_float3 Power;
    float Saturation;
    packed_float3 Luma;
} CdlTerms;

typedef struct SignalColor {
    packed_float4 Color;
} SignalColor;
