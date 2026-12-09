#pragma once

#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/noise.h"
#include "metal/shaders/shared/shader_types.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum GradientKindCode {
    GradientKindCodeLinear,
    GradientKindCodeRadial,
    GradientKindCodeAngular,
    GradientKindCodeBox,
} GradientKindCode;

typedef enum GridPatternCode {
    GridPatternCodeLines,
    GridPatternCodeChecker,
    GridPatternCodeBrick,
} GridPatternCode;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RampBins {
    uint32_t HasProfile;
    WaveProfileCode Profile;
    float Offset;
} RampBins;

typedef struct RampGradient {
    packed_float3x2 Frame;
    packed_float2 Extent;
    GradientKindCode Kind;
} RampGradient;

typedef struct StripeLayer {
    packed_float3x2 Frame;
    float Bend;
    float Wavelength;
    float Start;
} StripeLayer;

typedef struct GridLayer {
    packed_float3x2 Frame;
    SeedParameters Seed;
    GridPatternCode Pattern;
    float RowHeight;
    float BrickWidth;
    float Offset;
    int32_t OffsetFrequency;
    float Squash;
    int32_t SquashFrequency;
    float MortarSize;
    float Band;
} GridLayer;
