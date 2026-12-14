#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

// --- [MODELS] --------------------------------------------------------------------------

// --- [REGIONS]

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
    float radius;
    float rim;
    float reach;
    uint32_t regions;
} shader_control_merge;

typedef struct shader_spotlight {
    simd_float4 dim;
    simd_float4 rim_color;
    float feather;
    float rim;
    float desaturation;
    uint32_t regions;
} shader_spotlight;

// --- [CONTROLS]

typedef struct shader_pointer_light {
    simd_float4 color;
    simd_float4 radii;
    simd_float2 position;
    float radius;
    float presence;
    float border;
    float fill;
} shader_pointer_light;

typedef struct shader_contrast_veil {
    float text;
    float ratio;
    float limit;
    float softness;
    float blur;
    float history;
} shader_contrast_veil;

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
    float agitation;
    float phase;
    float level;
    float rim;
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
    float value;
    float tilt;
    float amplitude;
    float phase;
    float meniscus;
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
    simd_float2 axis;
    float progress;
    float width;
    float grid;
    float decay;
} shader_scan_reveal;

static_assert(sizeof(shader_region) == 32U && alignof(shader_region) == 16U);
static_assert(sizeof(shader_merge_region) == 48U && alignof(shader_merge_region) == 16U);
static_assert(sizeof(shader_control_merge) == 32U && alignof(shader_control_merge) == 16U);
static_assert(sizeof(shader_spotlight) == 48U && alignof(shader_spotlight) == 16U);
static_assert(sizeof(shader_pointer_light) == 64U && alignof(shader_pointer_light) == 16U);
static_assert(sizeof(shader_contrast_veil) == 24U && alignof(shader_contrast_veil) == 4U);
static_assert(sizeof(shader_selection_ants) == 48U && alignof(shader_selection_ants) == 16U);
static_assert(sizeof(shader_voice_orb) == 48U && alignof(shader_voice_orb) == 16U);
static_assert(sizeof(shader_pixel_loupe) == 96U && alignof(shader_pixel_loupe) == 16U);
static_assert(sizeof(shader_liquid_level) == 112U && alignof(shader_liquid_level) == 16U);
static_assert(sizeof(shader_hold_fill) == 96U && alignof(shader_hold_fill) == 16U);
static_assert(sizeof(shader_scan_reveal) == 48U && alignof(shader_scan_reveal) == 16U);
