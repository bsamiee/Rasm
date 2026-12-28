#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"

// --- [TYPES] ---------------------------------------------------------------------------

// --- [REVEALS]

typedef struct shader_reveal_line {
    float start;
    float end;
    uint32_t first;
    uint32_t last;
} shader_reveal_line;

typedef struct shader_reveal_slot {
    float start;
    float end;
    float rank;
} shader_reveal_slot;

typedef struct shader_glyph_reveal {
    float elapsed;
    float stagger;
    float duration;
    float grain;
    float rise;
    float blur;
    float softness;
    uint32_t vertical;
    uint32_t lines;
} shader_glyph_reveal;

typedef struct shader_group_reveal {
    float phase;
    float blur;
    float grain;
    float softness;
    uint32_t vertical;
} shader_group_reveal;

// --- [GAUGES]

typedef struct shader_radial_gauge {
    simd_float2 start_cap;
    simd_float2 end_cap;
    float progress MEANING("Turns shown, up to 2");
    float start MEANING("Turns from the right to the start");
    float radius;
    float inner_radius MEANING("Radius of the second turn, 0 where none fits");
    float width;
    float track_opacity;
    float glow_radius;
    float glow_opacity;
    float glow_falloff;
    float tick_length;
    float tick_width;
    uint32_t ticks;
    uint32_t colors;
} shader_radial_gauge;

// --- [FLOW]

typedef struct shader_flow_emission {
    simd_float2 extent;
    simd_float2 lifetime;
    uint32_t seed;
    shading_color_encoding encoding;
} shader_flow_emission;

typedef struct shader_flow_particle {
    simd_float2 position;
    float age;
    float lifetime;
    float radius;
    float gain;
    uint32_t generation;
    uint32_t reserved;
} shader_flow_particle;

typedef struct shader_flow_step {
    float travel;
    float elapsed;
} shader_flow_step;

typedef struct shader_trail_style {
    simd_float2 viewport;
    float radius MEANING("Pixels, 0 for the size of each particle");
    float reference MEANING("Pixels of travel at the end of the ramp");
    float age_falloff;
    float feather MEANING("Pixels over which the edge of a trail fades");
    uint32_t colors;
    uint32_t reserved;
} shader_trail_style;

static_assert(sizeof(shader_reveal_line) == 16U && alignof(shader_reveal_line) == 4U);
static_assert(sizeof(shader_reveal_slot) == 12U && alignof(shader_reveal_slot) == 4U);
static_assert(sizeof(shader_glyph_reveal) == 36U && alignof(shader_glyph_reveal) == 4U);
static_assert(sizeof(shader_group_reveal) == 20U && alignof(shader_group_reveal) == 4U);
static_assert(sizeof(shader_radial_gauge) == 72U && alignof(shader_radial_gauge) == 8U);
static_assert(sizeof(shader_flow_emission) == 24U && alignof(shader_flow_emission) == 8U);
static_assert(sizeof(shader_flow_particle) == 32U && alignof(shader_flow_particle) == 8U);
static_assert(sizeof(shader_flow_step) == 8U && alignof(shader_flow_step) == 4U);
static_assert(sizeof(shader_trail_style) == 32U && alignof(shader_trail_style) == 8U);
