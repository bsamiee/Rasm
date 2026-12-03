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
    BlendingModeCodeDissolve,
    BlendingModeCodeLinearBurn,
    BlendingModeCodeDarkerColor,
    BlendingModeCodeLighterColor,
    BlendingModeCodeVividLight,
    BlendingModeCodePinLight,
    BlendingModeCodeHardMix,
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

typedef struct CompositedParameters {
    BlendingModeCode Mode;
    float Opacity;
    PixelAlphaCompositionModeCode Alpha;
    uint32_t Masks;
} CompositedParameters;

typedef struct MaskParameters {
    MaskOperationCode Operation;
    uint32_t Inverted;
    MaskKeyCode Key;
    TableTexture Matte;
    packed_float3 Luminance;
    packed_float2 Levels;
} MaskParameters;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

// --- [ASSOCIATION]

inline auto unassociated(const float4 stored) -> float4 { return stored.a > 0.0F && stored.a < 1.0F ? float4(stored.rgb / stored.a, stored.a) : stored; }

inline auto associated(const float4 straight) -> float4 { return straight.a > 0.0F && straight.a < 1.0F ? float4(straight.rgb * straight.a, straight.a) : straight; }

// --- [NONSEPARABLE]

inline auto lum(const float3 color) -> float { return metal::dot(color, float3(0.3F, 0.59F, 0.11F)); }

inline auto sat(const float3 color) -> float { return metal::max3(color.r, color.g, color.b) - metal::min3(color.r, color.g, color.b); }

inline auto set_sat(const float3 color, const float saturation) -> float3 {
    const float range = sat(color);
    return range > 0.0F ? (color - metal::min3(color.r, color.g, color.b)) * (saturation / range) : float3(0.0F);
}

inline auto clip_color(const float3 shifted, const float level) -> float3 {
    const float least = metal::min3(shifted.r, shifted.g, shifted.b);
    const float most = metal::max3(shifted.r, shifted.g, shifted.b);
    const float lifted = least < 0.0F ? level / (level - least) : 1.0F;
    return metal::mix(float3(level), shifted, float3(level + lifted * (most - level) > 1.0F ? (1.0F - level) / (most - level) : lifted));
}

inline auto set_lum(const float3 color, const float level) -> float3 {
    const float3 shifted = color + (level - lum(color));
    return level >= 0.0F && level <= 1.0F ? clip_color(shifted, level) : shifted;
}

// --- [SEPARABLE]

inline auto screen(const float3 backdrop, const float3 source) -> float3 { return backdrop + source - backdrop * source; }

inline auto hard_light(const float3 backdrop, const float3 source) -> float3 { return metal::select(screen(backdrop, 2.0F * source - 1.0F), 2.0F * backdrop * source, source <= 0.5F); }

inline auto soft_light(const float3 backdrop, const float3 source) -> float3 {
    const float3 darkened = metal::select(metal::sqrt(backdrop), ((16.0F * backdrop - 12.0F) * backdrop + 4.0F) * backdrop, backdrop <= 0.25F);
    return metal::select(backdrop + (2.0F * source - 1.0F) * (darkened - backdrop), backdrop - (1.0F - 2.0F * source) * backdrop * (1.0F - backdrop), source <= 0.5F);
}

inline auto color_dodge(const float3 backdrop, const float3 source) -> float3 {
    return metal::select(metal::select(metal::min(float3(1.0F), backdrop / (1.0F - source)), float3(1.0F), source >= 1.0F), float3(0.0F), backdrop == 0.0F);
}

inline auto color_burn(const float3 backdrop, const float3 source) -> float3 {
    return metal::select(metal::select(1.0F - metal::min(float3(1.0F), (1.0F - backdrop) / source), float3(0.0F), source <= 0.0F), float3(1.0F), backdrop >= 1.0F);
}

// --- [MODES]

inline auto blend(const BlendingModeCode mode, const float3 backdrop, const float3 source) -> float3 {
    switch (mode) {
    case BlendingModeCodeNormal:
        return source;
    case BlendingModeCodeMultiply:
        return backdrop * source;
    case BlendingModeCodeScreen:
        return screen(backdrop, source);
    case BlendingModeCodeOverlay:
        return hard_light(source, backdrop);
    case BlendingModeCodeDarken:
        return metal::min(backdrop, source);
    case BlendingModeCodeLighten:
        return metal::max(backdrop, source);
    case BlendingModeCodeColorDodge:
        return color_dodge(backdrop, source);
    case BlendingModeCodeColorBurn:
        return color_burn(backdrop, source);
    case BlendingModeCodeHardLight:
        return hard_light(backdrop, source);
    case BlendingModeCodeSoftLight:
        return soft_light(backdrop, source);
    case BlendingModeCodeDifference:
        return metal::abs(backdrop - source);
    case BlendingModeCodeExclusion:
        return backdrop + source - 2.0F * backdrop * source;
    case BlendingModeCodeHue:
        return set_lum(set_sat(source, sat(backdrop)), lum(backdrop));
    case BlendingModeCodeSaturation:
        return set_lum(set_sat(backdrop, sat(source)), lum(backdrop));
    case BlendingModeCodeColor:
        return set_lum(source, lum(backdrop));
    case BlendingModeCodeLuminosity:
        return set_lum(backdrop, lum(source));
    case BlendingModeCodeAdd:
        return backdrop + source;
    case BlendingModeCodeSubtract:
        return backdrop - source;
    case BlendingModeCodeDivide:
        return metal::select(backdrop / source, backdrop, source == 0.0F);
    case BlendingModeCodeLinearLight:
        return backdrop + 2.0F * source - 1.0F;
    case BlendingModeCodeDissolve:
        return source;
    case BlendingModeCodeLinearBurn:
        return backdrop + source - 1.0F;
    case BlendingModeCodeDarkerColor:
        return metal::dot(source, float3(1.0F)) < metal::dot(backdrop, float3(1.0F)) ? source : backdrop;
    case BlendingModeCodeLighterColor:
        return metal::dot(source, float3(1.0F)) > metal::dot(backdrop, float3(1.0F)) ? source : backdrop;
    case BlendingModeCodeVividLight:
        return metal::select(color_dodge(backdrop, 2.0F * source - 1.0F), color_burn(backdrop, 2.0F * source), source <= 0.5F);
    case BlendingModeCodePinLight:
        return metal::select(metal::max(backdrop, 2.0F * source - 1.0F), metal::min(backdrop, 2.0F * source), source <= 0.5F);
    case BlendingModeCodeHardMix:
        return metal::step(float3(1.0F), backdrop + source);
    }
}

#endif
