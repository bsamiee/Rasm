#pragma once

#include "metal/shaders/shared/shader_types.h"
#ifdef __METAL_VERSION__
#include "metal/shaders/shared/msl/blend.h"
#endif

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
