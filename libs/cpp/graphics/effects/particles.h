#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#include "graphics/shading/color/spaces.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { ribbon_lanes = 32U, ribbon_segments = ribbon_lanes - 3U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) shader_image_pairing : uint32_t {
    shader_image_pairing_aligned,
    shader_image_pairing_covered,
    shader_image_pairing_authored
} shader_image_pairing;

typedef struct shader_image_placement {
    simd_float4 source;
    simd_float4 target;
} shader_image_placement;

typedef struct shader_image_particle_motion {
    float progress;
    float excursion;
    float radius;
    float shrink;
    float turbulence_scale;
    uint32_t slots;
    uint32_t seed;
} shader_image_particle_motion;

typedef struct shader_image_particle {
    simd_float4 point;
    simd_float4 ink;
} shader_image_particle;

typedef struct shader_ribbon_sample {
    simd_float4 point;
    simd_float4 side;
} shader_ribbon_sample;

typedef struct shader_ribbon_domain {
    simd_float4 minimum;
    simd_float4 extent;
    simd_float2 viewport;
    shading_color_encoding encoding;
} shader_ribbon_domain;

typedef struct shader_ribbon_style {
    simd_float4 viewport;
    simd_float4 root;
    simd_float4 tip;
    float softness;
} shader_ribbon_style;

static_assert(sizeof(shader_image_placement) == 32U && alignof(shader_image_placement) == 16U);
static_assert(sizeof(shader_image_particle_motion) == 28U && alignof(shader_image_particle_motion) == 4U);
static_assert(sizeof(shader_image_particle) == 32U && alignof(shader_image_particle) == 16U);
static_assert(sizeof(shader_ribbon_sample) == 32U && alignof(shader_ribbon_sample) == 16U);
static_assert(sizeof(shader_ribbon_domain) == 48U && alignof(shader_ribbon_domain) == 16U);
static_assert(sizeof(shader_ribbon_style) == 64U && alignof(shader_ribbon_style) == 16U);
