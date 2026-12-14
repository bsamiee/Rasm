#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shader_film_grain {
    float amount;
    float size;
    float chromatic;
    uint32_t frame;
} shader_film_grain;

typedef struct shader_film_damage {
    float weave;
    float flicker;
    float scratches;
    uint32_t frame;
} shader_film_damage;

typedef struct shader_phosphor {
    float curvature;
    float scanline;
    float mask;
    float lines;
} shader_phosphor;

typedef struct shader_tape_static {
    float tracking;
    float bleed;
    float snow;
    float sway;
    float tick;
    uint32_t seed;
} shader_tape_static;

typedef struct shader_block_glitch {
    float block;
    float displacement;
    float density;
    uint32_t frame;
} shader_block_glitch;

typedef struct shader_jpeg {
    int32_t quality;
} shader_jpeg;

typedef struct shader_dither {
    float levels;
    float spread;
    uint32_t seed;
} shader_dither;

typedef struct shader_halftone {
    float pitch;
    float angle;
} shader_halftone;

typedef struct shader_mosaic {
    float block;
    float bevel;
} shader_mosaic;

typedef struct shader_glyph_mosaic {
    float pitch;
} shader_glyph_mosaic;

static_assert(sizeof(shader_film_grain) == 16U && alignof(shader_film_grain) == 4U);
static_assert(sizeof(shader_film_damage) == 16U && alignof(shader_film_damage) == 4U);
static_assert(sizeof(shader_phosphor) == 16U && alignof(shader_phosphor) == 4U);
static_assert(sizeof(shader_tape_static) == 24U && alignof(shader_tape_static) == 4U);
static_assert(sizeof(shader_block_glitch) == 16U && alignof(shader_block_glitch) == 4U);
static_assert(sizeof(shader_jpeg) == 4U && alignof(shader_jpeg) == 4U);
static_assert(sizeof(shader_dither) == 12U && alignof(shader_dither) == 4U);
static_assert(sizeof(shader_halftone) == 8U && alignof(shader_halftone) == 4U);
static_assert(sizeof(shader_mosaic) == 8U && alignof(shader_mosaic) == 4U);
static_assert(sizeof(shader_glyph_mosaic) == 4U && alignof(shader_glyph_mosaic) == 4U);
