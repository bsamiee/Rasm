#pragma once

#ifndef __METAL_VERSION__
#include <array>
#include <cstdint>
#endif

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "graphics/vector/paints.h"

namespace rhino::widgets {

// --- [VALUES] --------------------------------------------------------------------------

CONSTANT uint32_t path_most_planes = 32U;

CONSTANT uint32_t stroke_most_gaps = 1U << 8U;

CONSTANT uint32_t inset_most_arcs = 1U << 12U;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SURFACES]

struct Surface_corner {
    packed_float4 clip;
    packed_float2 plane;
};

static_assert(sizeof(Surface_corner) == 24U && alignof(Surface_corner) == 4U);

#ifdef __METAL_VERSION__

struct Surface_fragment {
    float4 position [[position]];
    float2 plane [[user(locn0)]];
};

#endif

// --- [STROKES]

enum class __attribute__((flag_enum)) Stroke_ends : uint8_t { joined = 0U, start = 1U << 0U, finish = 1U << 1U };

struct Path_uniforms {
    struct Plane {
        packed_float4 equation;
    };

    packed_float4x4 projection;
    packed_float4x4 biased;
    packed_float4 radial;
    packed_float2 interval;
    uint32_t plane_count;
    uint32_t measured;
#ifdef __METAL_VERSION__
    metal::array<Plane, path_most_planes> planes;
#else
    std::array<Plane, path_most_planes> planes;
#endif
};

static_assert(sizeof(Path_uniforms) == 160U + 16U * path_most_planes && alignof(Path_uniforms) == 4U && __builtin_offsetof(Path_uniforms, planes) == 160U);

struct Stroke_point {
    simd_float4 clip;
    packed_float3 coord MEANING("Place in the gradient: along the stroke, or from the center of a radial one");
    float along MEANING("Pixels from the start of the stroke");
};

struct Dash_gap {
    simd_float2 ends MEANING("Pixels into the pattern where the gap opens and closes");
    simd_float2 dots MEANING("1 where the dash beside that end has no length and is drawn as a dot");
};

struct Stroke_uniforms {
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
    uint32_t ends;
    shading_texture_wrap across;
    vector_paint_kind gradient;
    uint16_t reserved;
};

static_assert(sizeof(Stroke_point) == 32U && alignof(Stroke_point) == 16U);
static_assert(sizeof(Dash_gap) == 16U && alignof(Dash_gap) == 8U);
static_assert(sizeof(Stroke_uniforms) == 96U && alignof(Stroke_uniforms) == 16U && __builtin_offsetof(Stroke_uniforms, gradient) == 92U);

// --- [BURSTS]

struct Burst_uniforms {
    simd_float4 color;
    simd_float2 center;
    simd_float2 extent;
    uint32_t seed;
    float progress;
    float point_size;
    float swelling;
    float solid MEANING("Share of the radius drawn at full strength");
#ifdef __METAL_VERSION__
    metal::array<uint32_t, 3> reserved;
#else
    std::array<uint32_t, 3> reserved;
#endif
};

static_assert(sizeof(Burst_uniforms) == 64U && alignof(Burst_uniforms) == 16U && __builtin_offsetof(Burst_uniforms, solid) == 48U);

// --- [INSETS]

enum class Inset_annotations : uint8_t { none, top_down, bottom_up };

struct Inset_uniforms {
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
    shading_color_alpha alpha;
    uint32_t annotations;
};

static_assert(sizeof(Inset_uniforms) == 96U && alignof(Inset_uniforms) == 16U && __builtin_offsetof(Inset_uniforms, annotations) == 92U);

}
