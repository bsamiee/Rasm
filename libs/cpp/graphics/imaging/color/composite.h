#pragma once

#include "graphics/shading/color/blending.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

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

typedef struct Placed_layer {
#ifdef __METAL_VERSION__
    metal::texture2d<float, metal::access::sample> picture;
#else
    metal_table_texture picture MEANING("Light of the layer, premultiplied. With mip levels it stays calm when drawn small");
#endif
    metal_packed_float3x2 frame MEANING("Map from a pixel of the canvas to a pixel of the layer, counted from the middle of its crop");
    packed_float2 crop_middle MEANING("Middle of the part shown, in shares of the picture");
    packed_float2 crop_size MEANING("Size of that part, in shares of the picture");
    float corner MEANING("Radius of the corners in pixels of the layer");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the layer that covers");
    Blending_parameters blending;
    Pixel_alpha_composition_mode_code alpha;
    uint32_t seed MEANING("Grain of a dissolve");
} Placed_layer;

typedef struct Color_fill {
    packed_float4 color MEANING("Light laid over the picture, premultiplied");
    Blending_parameters blending;
    uint32_t seed MEANING("Grain of a dissolve");
} Color_fill;

static_assert(sizeof(Composited_parameters) == 64U && alignof(Composited_parameters) == 8U);
static_assert(sizeof(Mask_parameters) == 40U && alignof(Mask_parameters) == 8U);
static_assert(sizeof(Placed_layer) == 96U && alignof(Placed_layer) == 8U);
static_assert(sizeof(Color_fill) == 52U && alignof(Color_fill) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto color_fill_applied(const float4 color, const float2 point, const Color_fill fill) -> float4 {
    return composite(fill.blending, pixel_alpha_composition_mode_code_src_over, color, packed_layer(float4(fill.color)), 1.0F, [&] { return dissolve_threshold(uint2(point), fill.seed); });
}
#endif
