#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#include "../imaging/finish/film.h"
#include "../imaging/finish/television.h"
#include "../shading/primitives.h"
#include "coverage.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shader_film_damage {
    shader_scatter specks;
    shader_scatter dirt;
    shader_scatter blotches;
    Damage_marks marks;
    Flicker_gain flutter;
    packed_float2 weave;
} shader_film_damage;

typedef struct shader_phosphor {
    Raster_parameters raster;
    float curvature;
} shader_phosphor;

typedef struct shader_tape_static {
    shader_varying density;
    Snow_parameters snow;
    Video_noise_parameters noise;
    float tracking;
    float bleed;
    float head_switch;
    float weave;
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
    uint32_t tinted;
} shader_glyph_mosaic;

static_assert(sizeof(shader_film_damage) == 1408U && alignof(shader_film_damage) == 16U);
static_assert(sizeof(shader_phosphor) == 80U && alignof(shader_phosphor) == 8U);
static_assert(sizeof(shader_tape_static) == 176U && alignof(shader_tape_static) == 16U);
static_assert(sizeof(shader_block_glitch) == 304U && alignof(shader_block_glitch) == 16U);
static_assert(sizeof(shader_dither) == 12U && alignof(shader_dither) == 4U);
static_assert(sizeof(shader_mosaic) == 20U && alignof(shader_mosaic) == 4U);
static_assert(sizeof(shader_glyph_mosaic) == 12U && alignof(shader_glyph_mosaic) == 4U);
