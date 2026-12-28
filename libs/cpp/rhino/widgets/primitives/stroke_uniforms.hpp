#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifndef __METAL_VERSION__
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { rhino_widget_stroke_most_gaps = 1U << 8U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rhino_widget_gradient_kind : uint32_t { rhino_widget_gradient_kind_linear, rhino_widget_gradient_kind_radial } rhino_widget_gradient_kind;

typedef enum rhino_widget_stroke_cap : uint32_t { rhino_widget_stroke_cap_flat, rhino_widget_stroke_cap_round } rhino_widget_stroke_cap;

typedef enum __attribute__((flag_enum)) rhino_widget_stroke_ends : uint32_t {
    rhino_widget_stroke_ends_joined = 0U,
    rhino_widget_stroke_ends_start = 1U << 0U,
    rhino_widget_stroke_ends_finish = 1U << 1U
} rhino_widget_stroke_ends;

typedef struct rhino_widget_stroke_point {
    simd_float4 clip;
    packed_float3 coord MEANING("Place in the gradient: along the stroke, or from the center of a radial one");
    float along MEANING("Pixels from the start of the stroke");
} rhino_widget_stroke_point;

typedef struct rhino_widget_gradient_stop {
    packed_float4 color;
    float position;
} rhino_widget_gradient_stop;

typedef struct rhino_widget_dash_gap {
    simd_float2 ends MEANING("Pixels into the pattern where the gap opens and closes");
    simd_float2 dots MEANING("1 where the dash beside that end has no length and is drawn as a dot");
} rhino_widget_dash_gap;

typedef struct rhino_widget_stroke_uniforms {
    simd_float4 color;
    simd_float4 halo;
    simd_float2 half_viewport MEANING("Pixels");
    float width;
    float taper_width;
    float end_width;
    float taper_position;
    float total MEANING("Pixels along the whole stroke");
    float spread MEANING("Pixels the halo reaches past the stroke");
    uint32_t dash_count;
    float dash_cycle;
    float repeat;
    uint32_t stop_count;
    uint32_t count MEANING("Points bound, with one neighbor at either end");
    rhino_widget_stroke_ends ends;
    rhino_widget_stroke_cap cap;
    rhino_widget_gradient_kind gradient;
} rhino_widget_stroke_uniforms;

static_assert(sizeof(rhino_widget_stroke_point) == 32U && alignof(rhino_widget_stroke_point) == 16U);
static_assert(sizeof(rhino_widget_gradient_stop) == 20U && alignof(rhino_widget_gradient_stop) == 4U);
static_assert(sizeof(rhino_widget_dash_gap) == 16U && alignof(rhino_widget_dash_gap) == 8U);
static_assert(sizeof(rhino_widget_stroke_uniforms) == 96U && alignof(rhino_widget_stroke_uniforms) == 16U && __builtin_offsetof(rhino_widget_stroke_uniforms, gradient) == 92U);

#ifndef __METAL_VERSION__
}
#endif
