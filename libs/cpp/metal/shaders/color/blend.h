#pragma once

#include "metal/shaders/shared/shader_types.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Blending_mode_code {
    blending_mode_code_normal,
    blending_mode_code_multiply,
    blending_mode_code_screen,
    blending_mode_code_overlay,
    blending_mode_code_darken,
    blending_mode_code_lighten,
    blending_mode_code_color_dodge,
    blending_mode_code_color_burn,
    blending_mode_code_hard_light,
    blending_mode_code_soft_light,
    blending_mode_code_difference,
    blending_mode_code_exclusion,
    blending_mode_code_hue,
    blending_mode_code_saturation,
    blending_mode_code_color,
    blending_mode_code_luminosity,
    blending_mode_code_add,
    blending_mode_code_subtract,
    blending_mode_code_divide,
    blending_mode_code_linear_light,
    blending_mode_code_dissolve,
    blending_mode_code_linear_burn,
    blending_mode_code_darker_color,
    blending_mode_code_lighter_color,
    blending_mode_code_vivid_light,
    blending_mode_code_pin_light,
    blending_mode_code_hard_mix,
} Blending_mode_code;

typedef enum Pixel_alpha_composition_mode_code {
    pixel_alpha_composition_mode_code_src_over,
    pixel_alpha_composition_mode_code_src,
    pixel_alpha_composition_mode_code_src_atop,
    pixel_alpha_composition_mode_code_src_in,
    pixel_alpha_composition_mode_code_src_out,
    pixel_alpha_composition_mode_code_dest,
    pixel_alpha_composition_mode_code_dest_atop,
    pixel_alpha_composition_mode_code_dest_over,
    pixel_alpha_composition_mode_code_dest_in,
    pixel_alpha_composition_mode_code_dest_out,
    pixel_alpha_composition_mode_code_clear,
    pixel_alpha_composition_mode_code_xor,
    pixel_alpha_composition_mode_code_plus,
} Pixel_alpha_composition_mode_code;

typedef enum Mask_operation_code {
    mask_operation_code_add,
    mask_operation_code_subtract,
    mask_operation_code_multiply,
} Mask_operation_code;

typedef enum Mask_key_code {
    mask_key_code_alpha,
    mask_key_code_lightness,
    mask_key_code_luminance,
    mask_key_code_clipping,
} Mask_key_code;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Composited_parameters {
    Blending_mode_code mode;
    float opacity;
    Pixel_alpha_composition_mode_code alpha;
    uint32_t masks;
} Composited_parameters;

typedef struct Mask_parameters {
    rasm_metal_table_texture matte;
    Mask_operation_code operation;
    uint32_t inverted;
    Mask_key_code key;
    packed_float2 levels;
    packed_float3 luminance;
} Mask_parameters;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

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

inline auto blend(const Blending_mode_code mode, const float3 backdrop, const float3 source) -> float3 {
    switch (mode) {
    case blending_mode_code_normal:
        return source;
    case blending_mode_code_multiply:
        return backdrop * source;
    case blending_mode_code_screen:
        return screen(backdrop, source);
    case blending_mode_code_overlay:
        return hard_light(source, backdrop);
    case blending_mode_code_darken:
        return metal::min(backdrop, source);
    case blending_mode_code_lighten:
        return metal::max(backdrop, source);
    case blending_mode_code_color_dodge:
        return color_dodge(backdrop, source);
    case blending_mode_code_color_burn:
        return color_burn(backdrop, source);
    case blending_mode_code_hard_light:
        return hard_light(backdrop, source);
    case blending_mode_code_soft_light:
        return soft_light(backdrop, source);
    case blending_mode_code_difference:
        return metal::abs(backdrop - source);
    case blending_mode_code_exclusion:
        return backdrop + source - 2.0F * backdrop * source;
    case blending_mode_code_hue:
        return set_lum(set_sat(source, sat(backdrop)), lum(backdrop));
    case blending_mode_code_saturation:
        return set_lum(set_sat(backdrop, sat(source)), lum(backdrop));
    case blending_mode_code_color:
        return set_lum(source, lum(backdrop));
    case blending_mode_code_luminosity:
        return set_lum(backdrop, lum(source));
    case blending_mode_code_add:
        return backdrop + source;
    case blending_mode_code_subtract:
        return backdrop - source;
    case blending_mode_code_divide:
        return metal::select(backdrop / source, backdrop, source == 0.0F);
    case blending_mode_code_linear_light:
        return backdrop + 2.0F * source - 1.0F;
    case blending_mode_code_dissolve:
        return source;
    case blending_mode_code_linear_burn:
        return backdrop + source - 1.0F;
    case blending_mode_code_darker_color:
        return metal::dot(source, float3(1.0F)) < metal::dot(backdrop, float3(1.0F)) ? source : backdrop;
    case blending_mode_code_lighter_color:
        return metal::dot(source, float3(1.0F)) > metal::dot(backdrop, float3(1.0F)) ? source : backdrop;
    case blending_mode_code_vivid_light:
        return metal::select(color_dodge(backdrop, 2.0F * source - 1.0F), color_burn(backdrop, 2.0F * source), source <= 0.5F);
    case blending_mode_code_pin_light:
        return metal::select(metal::max(backdrop, 2.0F * source - 1.0F), metal::min(backdrop, 2.0F * source), source <= 0.5F);
    case blending_mode_code_hard_mix:
        return metal::step(float3(1.0F), backdrop + source);
    }
}

#endif
