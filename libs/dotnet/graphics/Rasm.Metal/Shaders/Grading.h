#pragma once

#include <ShaderTypes.h>
#include <Transfers.h>

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum ZoneCurveCode {
    ZoneCurveCodeKept,
    ZoneCurveCodeForward,
    ZoneCurveCodeInverse,
    ZoneCurveCodeTailed,
} ZoneCurveCode;

typedef enum HueCurveKindCode {
    HueCurveKindCodeHueHue,
    HueCurveKindCodeHueSat,
    HueCurveKindCodeHueLum,
    HueCurveKindCodeLumSat,
    HueCurveKindCodeSatSat,
    HueCurveKindCodeLumLum,
    HueCurveKindCodeSatLum,
    HueCurveKindCodeHueFx,
} HueCurveKindCode;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct GradingStyleTerms {
    float SaturationScale;
    uint32_t HasEncoding;
    LogCurveTerms Encoding;
} GradingStyleTerms;

typedef struct PrimaryTerms {
    packed_float3 Offset;
    float Anchor;
    packed_float3 Scale;
    float Black;
    float White;
    packed_float3 Power;
    packed_float3 Luminance;
    float Saturation;
    float Vibrance;
    float ClampBlack;
    float ClampWhite;
} PrimaryTerms;

typedef struct ToneTerms {
    GradingStyleTerms Style;
    TableTexture Zones;
} ToneTerms;

typedef struct RgbCurveTerms {
    GradingStyleTerms Style;
    float PreserveHue;
    TableTexture Curves;
} RgbCurveTerms;

typedef struct HueCurveTerms {
    GradingStyleTerms Style;
    packed_float3 Luminance;
    TableTexture Curves;
} HueCurveTerms;

typedef struct HueRangeTerms {
    packed_float3 Center;
    packed_float3 Width;
    packed_float3 Softness;
    GradingStyleTerms Style;
    packed_float3 Luminance;
    float Shift;
    float Saturation;
    float Gain;
    uint32_t Isolated;
} HueRangeTerms;

typedef struct WheelsTerms {
    packed_float4 Global;
    packed_float4 Shadows;
    packed_float4 Midtones;
    packed_float4 Highlights;
    float ShadowsEnd;
    float HighlightsStart;
    float HighlightsWidth;
    packed_float3 Luminance;
} WheelsTerms;

typedef struct RampTerms {
    packed_float3 Luminance;
    float Offset;
    TableTexture Colors;
    TableTexture Positions;
} RampTerms;
