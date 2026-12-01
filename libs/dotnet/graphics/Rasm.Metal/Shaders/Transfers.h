#pragma once

#include <ShaderTypes.h>

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum LowerSegmentCode {
    LowerSegmentCodeLogarithmic,
    LowerSegmentCodePower,
} LowerSegmentCode;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct LogCurveTerms {
    float Base;
    packed_float3 LogSideSlope;
    packed_float3 LogSideOffset;
    packed_float3 LinSideSlope;
    packed_float3 LinSideOffset;
    uint32_t HasCamera;
    packed_float3 LinSideBreak;
    packed_float3 LinearSlope;
} LogCurveTerms;

typedef struct DynamicRangeTerms {
    float White;
    float Peak;
} DynamicRangeTerms;

typedef struct LogTerms {
    LogCurveTerms Curve;
    uint32_t Inverted;
} LogTerms;

typedef struct ExponentTerms {
    uint32_t MonCurve;
    uint32_t Mirror;
    uint32_t PassThru;
    uint32_t Forward;
    packed_float3 Power;
    packed_float3 Offset;
} ExponentTerms;

typedef struct TransferTerms {
    uint32_t Inverted;
} TransferTerms;

typedef struct TransferGammaTerms {
    TransferTerms Transfer;
    float Exponent;
    float Offset;
} TransferGammaTerms;

typedef struct TransferPqTerms {
    TransferTerms Transfer;
    DynamicRangeTerms Range;
} TransferPqTerms;

typedef struct TransferHlgTerms {
    TransferTerms Transfer;
    DynamicRangeTerms Range;
    packed_float3 Luminance;
} TransferHlgTerms;

typedef struct TransferLogTerms {
    TransferTerms Transfer;
    LogCurveTerms Curve;
    uint32_t HasLower;
    LowerSegmentCode Lower;
    float Joint;
    LogCurveTerms Below;
    float Scale;
    float Shift;
    float Exponent;
} TransferLogTerms;
