#pragma once

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_layer_group_corners = 10 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((flag_enum)) effect_layer_parts : uint32_t {
    effect_layer_parts_none = 0U,
    effect_layer_parts_body MEANING("An effect_layer_body") = 1U << 0U,
    effect_layer_parts_styles MEANING("An effect_layer_styles, laid over that body") = 1U << 1U
} effect_layer_parts;

typedef struct effect_layer_canvas {
    packed_float2 size MEANING("Points across and down the target");
    float pixel MEANING("Points across one of its pixels");
    metal_display_encoding encoding MEANING("Form of its colors");
} effect_layer_canvas;

typedef struct effect_layer_group {
    simd_float4 rectangle MEANING("Place of the group on the target, as origin and size in points. Its regions count from that corner");
    float reach PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points drawn around it, for what its styles and lines throw outside");
    float opening MEANING("Points in from its sides to the empty middle, which is left out. Below 0 to draw all of it");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the group in the result");
    effect_layer_parts parts MEANING("What the group is made of");
    uint32_t body MEANING("Bytes from the start of the rows to its body, whose own rows follow it");
    uint32_t styles MEANING("Bytes from the start of the rows to its styles, whose own rows follow them");
    uint32_t first_color MEANING("First of its colors");
    uint32_t reserved;
} effect_layer_group;

static_assert(sizeof(effect_layer_canvas) == 16U && alignof(effect_layer_canvas) == 4U);
static_assert(sizeof(effect_layer_group) == 48U && alignof(effect_layer_group) == 16U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
static inline float effect_layer_opening(const float corner, const float depth) {
    const float curved = 0.29289322F * corner + 0.70710678F * depth;
    return depth > curved ? depth : curved;
}
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif
