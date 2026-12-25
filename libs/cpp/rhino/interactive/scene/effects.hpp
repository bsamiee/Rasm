#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>

#include "graphics/shading/primitives.h"
#endif

#ifndef __METAL_VERSION__
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { stroke_most_gaps = 1U << 8U, inset_most_arcs = 1U << 12U };

// --- [TYPES] ---------------------------------------------------------------------------

enum Gradient_mode : uint32_t { gradient_mode_linear, gradient_mode_radial };

enum Stroke_cap : uint32_t { stroke_cap_flat, stroke_cap_round };

enum Stroke_ends : uint32_t { stroke_ends_joined = 0U, stroke_ends_start = 1U, stroke_ends_finish = 2U, stroke_ends_both = 3U };

struct Stroke_point {
    simd_float4 clip;
    packed_float3 coord;
    float along;
};

struct Gradient_stop {
    packed_float4 color;
    float position;
};

struct Dash_gap {
    simd_float2 ends;
    simd_float2 dots;
};

struct Stroke_uniforms {
    simd_float4 color;
    simd_float4 halo;
    simd_float2 half_viewport;
    float width;
    float taper_width;
    float end_width;
    float taper_position;
    float total;
    float spread;
    uint32_t dash_count;
    float dash_cycle;
    float repeat;
    uint32_t stop_count;
    uint32_t count;
    Stroke_ends ends;
    Stroke_cap cap;
    Gradient_mode mode;
};

struct Burst_uniforms {
    simd_float4 color;
    simd_float2 center;
    simd_float2 extent;
    uint32_t seed;
    float progress;
    float point_size;
    float swelling;
    float solid;
};

struct Surface_vertex {
    packed_float4 clip;
    packed_float3 world;
    packed_float2 plane;
};

enum Inset_annotations : uint32_t { inset_annotations_none, inset_annotations_top_down, inset_annotations_bottom_up };

struct Inset_uniforms {
    simd_float4 ink;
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
    float ruler;
    float baseline;
    float weight;
    uint32_t clip_count;
    uint32_t associated_alpha;
    uint32_t opaque;
    Inset_annotations annotations;
};

#ifndef __METAL_VERSION__
}
#endif
