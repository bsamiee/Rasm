#pragma once

#include "../../shading/primitives.h"
#ifdef __METAL_VERSION__
#include "../../shading/blend.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Mask_operation_code { mask_operation_code_add, mask_operation_code_subtract, mask_operation_code_multiply } Mask_operation_code;

typedef enum Mask_key_code { mask_key_code_alpha, mask_key_code_lightness, mask_key_code_luminance, mask_key_code_clipping } Mask_key_code;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Composited_parameters {
    Blending_mode_code mode;
    float opacity;
    Pixel_alpha_composition_mode_code alpha;
    uint32_t masks;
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

static_assert(sizeof(Composited_parameters) == 16U && alignof(Composited_parameters) == 4U);
static_assert(sizeof(Mask_parameters) == 40U && alignof(Mask_parameters) == 8U);
