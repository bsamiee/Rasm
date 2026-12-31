#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/primitives.h"

#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/imaging/masks/selection.h"
#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(color) imaging_layer {
#ifdef __METAL_VERSION__
    metal::texture2d<float, metal::access::sample> picture;
    metal::texture2d<float, metal::access::sample> transmission;
    metal::texture2d<float, metal::access::sample> mask;
#else
    shading_texture_table picture MEANING("Picture it lays");
    shading_texture_table transmission MEANING("Light the layer lets through at each point, as colored glass does. It lies as the layer lies");
    shading_texture_table mask MEANING("What is selected of the canvas, from 0 to 1 in red, at any size. One matte serves any number of layers");
#endif
    shading_blend_settings blending;
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the layer that covers");
    shading_blend_operator alpha;
    uint32_t fields MEANING("Place of its own chain among the bytes of all chains, counted from 1, for a mask that reads the canvas beneath the layer or moves with it. 0 for none");
    uint32_t seed SEED("Grain of a dissolve");
    uint32_t placed MEANING("1 lays the layer by its frame, 0 pixel for pixel from the first corner, over the whole canvas");
    float corner MEANING("Radius of the corners in pixels of the layer");
    packed_float3x2 frame MEANING("Map from a pixel of the canvas to a pixel of the layer, counted from the middle of its crop");
    packed_float2 crop_middle MEANING("Middle of the part shown, in shares of the picture");
    packed_float2 crop_size MEANING("Size of that part, in shares of the picture");
} imaging_layer;

typedef enum __attribute__((enum_extensibility(closed))) imaging_layer_constant : uint32_t {
    imaging_layer_constant_follow MEANING("1 where a layer has a chain of its own, which takes the canvas and the chains after the size of the target")
} imaging_layer_constant;

typedef struct imaging_color_fill {
    packed_float4 color MEANING("Light laid over the picture, premultiplied");
    shading_blend_settings blending;
    uint32_t seed SEED("Grain of a dissolve");
} imaging_color_fill;

static_assert(sizeof(imaging_layer) == 120U && alignof(imaging_layer) == 8U && __builtin_offsetof(imaging_layer, blending) == 24U && __builtin_offsetof(imaging_layer, frame) == 80U);
static_assert(sizeof(imaging_color_fill) == 52U && alignof(imaging_color_fill) == 4U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef enum __attribute__((enum_extensibility(open))) imaging_layers_role : uint32_t {
    imaging_layers_role_ground MEANING("Picture beneath the layers, none for a clear one"),
    imaging_layers_role_picture MEANING("The finished stack"),
    imaging_layers_role_laid MEANING("First picture its layers name. The others take the roles after it, then come those its chains read, chain by chain")
} imaging_layers_role;

typedef struct imaging_layers {
    const imaging_layer* _Nullable layers
        MEANING("From the lowest to the highest. A picture has its number among those its layers name in place of a handle, and fields the number of a chain below, both "
                "counted from 1. 0 for none");
    size_t layer_count;
    const void* _Nonnull const* _Nullable fields MEANING("Chains as field_graph_lower writes them with imaging_key_type as the first added type. A picture without a slot is the canvas beneath a "
                                                         "layer, and the frame of a piece counts pixels of the layer from the middle of its crop");
    size_t field_count;
    imaging_canvas canvas MEANING("Lengths and time those fields are read in");
    uint32_t onto MEANING("1 lays them over what the finished picture already holds. 0 starts from the ground, or from a clear picture");
} imaging_layers;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Pass that lays every layer of a stack in one draw") size_t imaging_layers_plan(
    const imaging_layers* stack, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#else

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto color_fill_applied(const float4 color, const float2 point, const imaging_color_fill fill) -> float4 {
    return composite(fill.blending, shading_blend_operator_source_over, color, packed_layer(float4(fill.color)), 1.0F, [&] { return dissolve_threshold(uint2(point), fill.seed); });
}

#endif
