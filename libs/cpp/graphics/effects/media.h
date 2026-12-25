#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#include "../imaging/media/tubes.h"
#include "../imaging/media/film_damage.h"
#include "../imaging/media/video_signals.h"
#include "../shading/primitives.h"
#include "coverage.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shader_film_damage {
    Picture_damage picture;
    Flicker_gain flutter;
    packed_float2 weave;
} shader_film_damage;

typedef struct shader_tube_display {
    Display_view view;
    Display_tube tube;
} shader_tube_display;

typedef struct shader_tape_static {
    shader_varying dropouts;
    Video_path path;
} shader_tape_static;

typedef struct shader_block_glitch {
    shader_scatter blocks;
    float aspect;
    float displacement;
    packed_float2 split;
    float corruption;
    float stops;
} shader_block_glitch;

typedef struct shader_dither {
    float levels;
    float spread;
    uint32_t seed;
    uint32_t frame;
    uint32_t doublings;
} shader_dither;

typedef struct shader_mosaic {
    float block;
    float grout;
    float bevel;
    packed_float2 light;
} shader_mosaic;

typedef struct shader_glyph_mosaic {
    float pitch;
    float follow;
} shader_glyph_mosaic;

static_assert(sizeof(shader_film_damage) == 124U && alignof(shader_film_damage) == 4U);
static_assert(sizeof(shader_tube_display) == 840U && alignof(shader_tube_display) == 4U);
static_assert(sizeof(shader_tape_static) == 384U && alignof(shader_tape_static) == 16U);
static_assert(sizeof(shader_block_glitch) == 528U && alignof(shader_block_glitch) == 16U);
static_assert(sizeof(shader_dither) == 20U && alignof(shader_dither) == 4U);
static_assert(sizeof(shader_mosaic) == 20U && alignof(shader_mosaic) == 4U);
static_assert(sizeof(shader_glyph_mosaic) == 8U && alignof(shader_glyph_mosaic) == 4U);
