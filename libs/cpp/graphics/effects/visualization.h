#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "illumination.h"

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { shader_most_extrusion_steps = 256U, shader_most_bevel_heights = 256U };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [GLYPHS]

typedef struct shader_glyph_tile {
    packed_float4 crop MEANING("Low corner and size of the glyph in its atlas");
    float weight MEANING("Texels the outline grows");
} shader_glyph_tile;

typedef struct SUBJECT(form) shader_glyph_halo {
    float radius MEANING("Texels from the edge at which the glow ends");
    float falloff MEANING("Times the glow halves over that radius");
    float shoulder PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the radius after which it fades to nothing");
} shader_glyph_halo;

typedef struct SUBJECT(form) shader_glyph_solid {
    simd_float4 face;
    simd_float4 wall;
    simd_float4 outline;
    simd_float4 glow;
    simd_float4 shadow;
    simd_float2 shadow_offset;
    simd_float2 extrusion MEANING("Texels the back of the letter is shifted");
    shader_glyph_tile tile;
    shader_glyph_halo halo;
    shader_illumination room;
    float outline_width;
    float shadow_feather;
    float bevel MEANING("Texels from the edge over which the face rises");
    float height MEANING("Texels it rises, below 0 for a letter cut into its ground, 0 for a flat one without light");
    float refractive_index PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of the face, which sets how much it mirrors") USUAL(1.3F, 1.8F);
    float occlusion PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light a wall loses at its foot");
    uint32_t steps PARAMETER(parameter_unit_one, 1U, shader_most_extrusion_steps, "Steps along the extrusion");
    uint32_t profile PARAMETER(parameter_unit_one, 0U, shader_most_bevel_heights, "Heights from 0 to 1 across the bevel, bound behind the lamps. 0 for a round edge, 2 for a straight cut");
} shader_glyph_solid;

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

// --- [STROKES]

typedef struct shader_stroke_vertex {
    simd_float2 at;
    float radius;
    float along;
} shader_stroke_vertex;

typedef struct shader_stroke_piece {
    uint32_t track;
    uint32_t vertex_index MEANING("First vertex of the segment, all bits set for the quad that resolves the track");
} shader_stroke_piece;

typedef struct SUBJECT(form) shader_stroke_track {
    simd_float4 color;
    simd_float4 highlight;
    simd_float2 origin;
    simd_float2 size;
    simd_uint2 vertices;
    simd_float2 arrow MEANING("Half the width and half the length of the arrow, 0 for none");
    simd_float2 tilt MEANING("Lean of the pen on the page, 1 where it lies flat");
    float progress PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the length drawn");
    float spacing;
    float pulse_length MEANING("Pixels of a pulse, 0 for none");
    float pulse_phase;
    float pulse_feather;
    float arrow_apex;
    float pressure_radius MEANING("Radius drawn at full pressure, 0 for even color");
    uint32_t reserved[3];
} shader_stroke_track;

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

static_assert(sizeof(shader_glyph_tile) == 20U && alignof(shader_glyph_tile) == 4U);
static_assert(sizeof(shader_glyph_halo) == 12U && alignof(shader_glyph_halo) == 4U);
static_assert(sizeof(shader_glyph_solid) == 256U && alignof(shader_glyph_solid) == 16U);
static_assert(sizeof(shader_reveal_line) == 16U && alignof(shader_reveal_line) == 4U);
static_assert(sizeof(shader_reveal_slot) == 12U && alignof(shader_reveal_slot) == 4U);
static_assert(sizeof(shader_glyph_reveal) == 36U && alignof(shader_glyph_reveal) == 4U);
static_assert(sizeof(shader_group_reveal) == 20U && alignof(shader_group_reveal) == 4U);
static_assert(sizeof(shader_radial_gauge) == 72U && alignof(shader_radial_gauge) == 8U);
static_assert(sizeof(shader_stroke_vertex) == 16U && alignof(shader_stroke_vertex) == 8U);
static_assert(sizeof(shader_stroke_piece) == 8U && alignof(shader_stroke_piece) == 4U);
static_assert(sizeof(shader_stroke_track) == 112U && alignof(shader_stroke_track) == 16U);
static_assert(sizeof(shader_flow_emission) == 24U && alignof(shader_flow_emission) == 8U);
static_assert(sizeof(shader_flow_particle) == 32U && alignof(shader_flow_particle) == 8U);
static_assert(sizeof(shader_flow_step) == 8U && alignof(shader_flow_step) == 4U);
static_assert(sizeof(shader_trail_style) == 32U && alignof(shader_trail_style) == 8U);
