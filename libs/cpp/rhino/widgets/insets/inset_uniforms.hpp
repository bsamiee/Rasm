#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifndef __METAL_VERSION__
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { rhino_widget_inset_most_arcs = 1U << 12U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rhino_widget_inset_annotations : uint32_t {
    rhino_widget_inset_annotations_none,
    rhino_widget_inset_annotations_top_down,
    rhino_widget_inset_annotations_bottom_up
} rhino_widget_inset_annotations;

typedef struct rhino_widget_inset_uniforms {
    simd_float4 rim;
    simd_float4 halo;
    simd_float4 wash;
    simd_float2 center;
    simd_float2 texel;
    float radius;
    float width;
    float spread;
    float opacity;
    uint32_t nearest;
    uint32_t clip_count;
    uint32_t associated_alpha;
    uint32_t opaque;
    rhino_widget_inset_annotations annotations;
} rhino_widget_inset_uniforms;

static_assert(sizeof(rhino_widget_inset_uniforms) == 112U && alignof(rhino_widget_inset_uniforms) == 16U && __builtin_offsetof(rhino_widget_inset_uniforms, annotations) == 96U);

#ifndef __METAL_VERSION__
}
#endif
