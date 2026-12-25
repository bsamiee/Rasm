#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shader_region {
    simd_float4 rectangle;
    simd_float4 radii;
} shader_region;

typedef struct shader_merge_region {
    shader_region region;
    simd_float4 fill;
} shader_merge_region;

typedef struct shader_control_merge {
    simd_float4 rim_color;
    simd_float2 light;
    float radius;
    float rim;
    float reach;
    float shading;
    float support;
    uint32_t regions;
} shader_control_merge;

typedef struct shader_pointer_light {
    simd_float4 color;
    simd_float4 radii;
    simd_float2 position;
    float radius;
    float presence;
    float border;
    float fill;
    float falloff;
} shader_pointer_light;

typedef struct shader_contrast_veil {
    float dark;
    float light;
    float pole;
    float limit;
    float softness;
    float blur;
    float history;
    float center;
} shader_contrast_veil;

typedef struct shader_spotlight {
    simd_float4 dim;
    simd_float4 rim_color;
    float feather;
    float rim;
    float desaturation;
    float falloff;
    uint32_t regions;
} shader_spotlight;

typedef struct shader_selection_ants {
    simd_float4 first;
    simd_float4 second;
    float phase;
    float dash;
    float width;
    float range;
} shader_selection_ants;

typedef struct shader_voice_orb {
    simd_float4 color;
    simd_float4 bands;
    simd_float4 ribbon;
    simd_float4 highlight;
    simd_float2 glint;
    simd_float2 opacity;
    float agitation;
    float phase;
    float level;
    float rim;
    float frequency;
    float turbulence;
    float emission;
    uint32_t seed;
    float gloss;
    float highlight_gain;
    float ribbon_gain;
    float halo_gain;
} shader_voice_orb;

typedef struct shader_pixel_loupe {
    shader_region region;
    simd_float4 grid;
    simd_float4 mark;
    simd_float2 center;
    simd_float2 anchor;
    simd_float2 marked;
    float zoom;
} shader_pixel_loupe;

typedef struct shader_liquid_level {
    shader_region region;
    simd_float4 top;
    simd_float4 bottom;
    simd_float4 rim;
    simd_float2 waves;
    simd_float2 phase;
    simd_float2 back_phase;
    float value;
    float tilt;
    float amplitude;
    float meniscus;
    float noise;
    uint32_t seed;
} shader_liquid_level;

typedef struct shader_hold_fill {
    shader_region region;
    simd_float4 fill;
    simd_float4 rim;
    simd_float2 press;
    float progress;
    float radius;
    float edge;
} shader_hold_fill;

typedef struct shader_scan_reveal {
    simd_float4 color;
    simd_float4 tint;
    simd_float2 axis;
    float progress;
    float width;
    float grid;
    float decay;
    float feather;
    float guides;
} shader_scan_reveal;

static_assert(sizeof(shader_region) == 32U && alignof(shader_region) == 16U);
static_assert(sizeof(shader_merge_region) == 48U && alignof(shader_merge_region) == 16U);
static_assert(sizeof(shader_control_merge) == 48U && alignof(shader_control_merge) == 16U);
static_assert(sizeof(shader_pointer_light) == 64U && alignof(shader_pointer_light) == 16U);
static_assert(sizeof(shader_contrast_veil) == 32U && alignof(shader_contrast_veil) == 4U);
static_assert(sizeof(shader_spotlight) == 64U && alignof(shader_spotlight) == 16U);
static_assert(sizeof(shader_selection_ants) == 48U && alignof(shader_selection_ants) == 16U);
static_assert(sizeof(shader_voice_orb) == 128U && alignof(shader_voice_orb) == 16U);
static_assert(sizeof(shader_pixel_loupe) == 96U && alignof(shader_pixel_loupe) == 16U);
static_assert(sizeof(shader_liquid_level) == 128U && alignof(shader_liquid_level) == 16U);
static_assert(sizeof(shader_hold_fill) == 96U && alignof(shader_hold_fill) == 16U);
static_assert(sizeof(shader_scan_reveal) == 64U && alignof(shader_scan_reveal) == 16U);

#ifdef __METAL_VERSION__
#include "../shading/fields.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto corner_radius(const float4 radii, const float2 local) -> float {
    const float2 sides = metal::select(radii.xz, radii.yw, local.x > 0.0F);
    return metal::select(sides.x, sides.y, local.y > 0.0F);
}

static inline auto region_contour(const float2 point, const shader_region region) -> Field_contour {
    const float2 half_size = 0.5F * region.rectangle.zw;
    const float2 local = point - (region.rectangle.xy + half_size);
    return metal::all(half_size > 0.0F) ? sdf_shape_contour(local, half_size, corner_radius(region.radii, local), true) : Field_contour{INFINITY, float2(0.0F)};
}

static inline auto region_reach(const float2 point, const float4 rectangle) -> float {
    const float2 outside = metal::max(rectangle.xy - point, point - rectangle.xy - rectangle.zw);
    return metal::max3(outside.x, outside.y, 0.0F);
}
#endif
