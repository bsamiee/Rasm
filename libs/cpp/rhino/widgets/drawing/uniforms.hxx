#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/textures.h"
#include "graphics/vector/paints.h"

#ifndef __METAL_VERSION__
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { rhino_widget_path_most_planes = 32U };

enum : uint32_t { rhino_widget_stroke_most_gaps = 1U << 8U };

enum : uint32_t { rhino_widget_inset_most_arcs = 1U << 12U };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SURFACES]

struct rhino_widget_surface_corner {
    packed_float4 clip;
    packed_float3 world;
    packed_float2 plane;
};

static_assert(sizeof(rhino_widget_surface_corner) == 36U && alignof(rhino_widget_surface_corner) == 4U);

#ifdef __METAL_VERSION__

struct Surface_fragment {
    float4 position [[position]];
    float2 plane [[user(locn0)]];
};

#endif

// --- [STROKES]

enum rhino_widget_stroke_cap : uint32_t { rhino_widget_stroke_cap_flat, rhino_widget_stroke_cap_round };

enum __attribute__((flag_enum)) rhino_widget_stroke_ends : uint32_t { rhino_widget_stroke_ends_joined = 0U, rhino_widget_stroke_ends_start = 1U << 0U, rhino_widget_stroke_ends_finish = 1U << 1U };

struct rhino_widget_path {
    packed_float4x4 projection;
    packed_float4x4 biased;
    packed_float4 radial;
    packed_float2 interval;
    uint32_t plane_count;
    uint32_t measured;
    packed_float4 planes[rhino_widget_path_most_planes];
};

static_assert(sizeof(rhino_widget_path) == 160U + 16U * rhino_widget_path_most_planes && alignof(rhino_widget_path) == 4U && __builtin_offsetof(rhino_widget_path, planes) == 160U);

struct rhino_widget_stroke_point {
    simd_float4 clip;
    packed_float3 coord MEANING("Place in the gradient: along the stroke, or from the center of a radial one");
    float along MEANING("Pixels from the start of the stroke");
};

struct rhino_widget_dash_gap {
    simd_float2 ends MEANING("Pixels into the pattern where the gap opens and closes");
    simd_float2 dots MEANING("1 where the dash beside that end has no length and is drawn as a dot");
};

struct rhino_widget_stroke_uniforms {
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
    float turns MEANING("Times the ramp runs from place 0 to place 1");
    uint32_t stop_count;
    uint32_t count MEANING("Points bound, with one neighbor at either end");
    rhino_widget_stroke_ends ends;
    rhino_widget_stroke_cap cap;
    shading_texture_wrap across;
    vector_paint_kind gradient;
};

static_assert(sizeof(rhino_widget_stroke_point) == 32U && alignof(rhino_widget_stroke_point) == 16U);
static_assert(sizeof(rhino_widget_dash_gap) == 16U && alignof(rhino_widget_dash_gap) == 8U);
static_assert(sizeof(rhino_widget_stroke_uniforms) == 112U && alignof(rhino_widget_stroke_uniforms) == 16U && __builtin_offsetof(rhino_widget_stroke_uniforms, gradient) == 96U);

// --- [BURSTS]

struct rhino_widget_burst_uniforms {
    simd_float4 color;
    simd_float2 center;
    simd_float2 extent;
    uint32_t seed;
    float progress;
    float point_size;
    float swelling;
    float solid MEANING("Share of the radius drawn at full strength");
};

static_assert(sizeof(rhino_widget_burst_uniforms) == 64U && alignof(rhino_widget_burst_uniforms) == 16U && __builtin_offsetof(rhino_widget_burst_uniforms, solid) == 48U);

// --- [INSETS]

enum rhino_widget_inset_annotations : uint32_t { rhino_widget_inset_annotations_none, rhino_widget_inset_annotations_top_down, rhino_widget_inset_annotations_bottom_up };

struct rhino_widget_inset_uniforms {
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
};

static_assert(sizeof(rhino_widget_inset_uniforms) == 112U && alignof(rhino_widget_inset_uniforms) == 16U && __builtin_offsetof(rhino_widget_inset_uniforms, annotations) == 96U);

#ifndef __METAL_VERSION__
}
#endif
