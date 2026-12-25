#pragma once

#include "../../shading/blend.h"
#include "../../shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Composited_limit : uint32_t { composited_limit_masks = 32U, composited_limit_layers = 64U } Composited_limit;

typedef enum Mask_operation_code : uint32_t { mask_operation_code_add, mask_operation_code_subtract, mask_operation_code_multiply } Mask_operation_code;

typedef enum Mask_key_code : uint32_t { mask_key_code_alpha, mask_key_code_lightness, mask_key_code_luminance, mask_key_code_clipping } Mask_key_code;

typedef struct Composited_parameters {
    metal_table_texture ground;
    metal_table_texture transmission;
    Blending_parameters blending;
    float opacity;
    Pixel_alpha_composition_mode_code alpha;
    uint32_t masks;
    uint32_t seed;
} Composited_parameters;

typedef struct Mask_parameters {
#ifdef __METAL_VERSION__
    metal::texture2d<float, metal::access::sample> matte;
#else
    metal_table_texture matte;
#endif
    Mask_operation_code operation;
    uint32_t inverted;
    Mask_key_code key;
    packed_float2 levels;
    packed_float3 luminance;
} Mask_parameters;

static_assert(sizeof(Composited_parameters) == 64U && alignof(Composited_parameters) == 8U);
static_assert(sizeof(Mask_parameters) == 40U && alignof(Mask_parameters) == 8U);
