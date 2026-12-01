#pragma once

#include <ShaderTypes.h>

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum BlendingModeCode {
    BlendingModeCodeNormal,
    BlendingModeCodeMultiply,
    BlendingModeCodeScreen,
    BlendingModeCodeOverlay,
    BlendingModeCodeDarken,
    BlendingModeCodeLighten,
    BlendingModeCodeColorDodge,
    BlendingModeCodeColorBurn,
    BlendingModeCodeHardLight,
    BlendingModeCodeSoftLight,
    BlendingModeCodeDifference,
    BlendingModeCodeExclusion,
    BlendingModeCodeHue,
    BlendingModeCodeSaturation,
    BlendingModeCodeColor,
    BlendingModeCodeLuminosity,
    BlendingModeCodeAdd,
    BlendingModeCodeSubtract,
    BlendingModeCodeDivide,
    BlendingModeCodeLinearLight,
} BlendingModeCode;

typedef enum PixelAlphaCompositionModeCode {
    PixelAlphaCompositionModeCodeSrcOver,
    PixelAlphaCompositionModeCodeSrc,
    PixelAlphaCompositionModeCodeSrcAtop,
    PixelAlphaCompositionModeCodeSrcIn,
    PixelAlphaCompositionModeCodeSrcOut,
    PixelAlphaCompositionModeCodeDest,
    PixelAlphaCompositionModeCodeDestAtop,
    PixelAlphaCompositionModeCodeDestOver,
    PixelAlphaCompositionModeCodeDestIn,
    PixelAlphaCompositionModeCodeDestOut,
    PixelAlphaCompositionModeCodeClear,
    PixelAlphaCompositionModeCodeXor,
    PixelAlphaCompositionModeCodePlus,
} PixelAlphaCompositionModeCode;

typedef enum MaskOperationCode {
    MaskOperationCodeAdd,
    MaskOperationCodeSubtract,
    MaskOperationCodeMultiply,
} MaskOperationCode;

typedef enum MaskKeyCode {
    MaskKeyCodeAlpha,
    MaskKeyCodeLightness,
    MaskKeyCodeLuminance,
    MaskKeyCodeClipping,
} MaskKeyCode;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct CompositedTerms {
    BlendingModeCode Mode;
    float Opacity;
    PixelAlphaCompositionModeCode Alpha;
    uint32_t Masks;
} CompositedTerms;

typedef struct MaskTerms {
    MaskOperationCode Operation;
    uint32_t Inverted;
    MaskKeyCode Key;
    TableTexture Matte;
    packed_float3 Luminance;
    packed_float2 Levels;
} MaskTerms;
