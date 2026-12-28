#pragma once

#include "graphics/shading/color/blending.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Layer_limit : uint32_t { layer_limit_layers = 64U } Layer_limit;

typedef struct Layer_parameters {
    metal_table_texture ground MEANING("Picture beneath, where the target does not hold it yet");
#ifdef __METAL_VERSION__
    metal::texture2d<float, metal::access::sample> transmission;
#else
    metal_table_texture transmission MEANING("Light the layer lets through at each point, as colored glass does. It lies as the layer lies");
#endif
    Blending_parameters blending;
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the layer that covers");
    Pixel_alpha_composition_mode_code alpha;
    uint32_t terms MEANING("Terms of the selection that masks the layer, as records after this one");
    uint32_t seed MEANING("Grain of a dissolve");
    uint32_t placed MEANING("1 lays the layer by its frame, 0 pixel for pixel from the first corner");
    float corner MEANING("Radius of the corners in pixels of the layer");
    metal_packed_float3x2 frame MEANING("Map from a pixel of the canvas to a pixel of the layer, counted from the middle of its crop");
    packed_float2 crop_middle MEANING("Middle of the part shown, in shares of the picture");
    packed_float2 crop_size MEANING("Size of that part, in shares of the picture");
} Layer_parameters;

typedef struct Color_fill {
    packed_float4 color MEANING("Light laid over the picture, premultiplied");
    Blending_parameters blending;
    uint32_t seed MEANING("Grain of a dissolve");
} Color_fill;

static_assert(sizeof(Layer_limit) == 4U && alignof(Layer_limit) == 4U);
static_assert(sizeof(Layer_parameters) == 112U && alignof(Layer_parameters) == 8U);
static_assert(sizeof(Color_fill) == 52U && alignof(Color_fill) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto color_fill_applied(const float4 color, const float2 point, const Color_fill fill) -> float4 {
    return composite(fill.blending, pixel_alpha_composition_mode_code_src_over, color, packed_layer(float4(fill.color)), 1.0F, [&] { return dissolve_threshold(uint2(point), fill.seed); });
}
#endif
