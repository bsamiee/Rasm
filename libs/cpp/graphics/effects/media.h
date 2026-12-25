#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#include "../imaging/media/tubes.h"
#include "../imaging/media/video_signals.h"
#include "../imaging/procedural/cells.h"
#include "../shading/primitives.h"
#include "coverage.h"
#include "../imaging/media/displays.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shader_tube_display {
    Display_view view;
    Display_tube tube;
} shader_tube_display;

typedef struct shader_tape_static {
    shader_varying dropouts;
    Video_path path;
} shader_tape_static;

typedef struct shader_dither {
    float levels;
    float spread;
    uint32_t seed;
    uint32_t frame;
    uint32_t doublings;
} shader_dither;

typedef struct shader_mosaic {
    float block;
    Mosaic_finish finish;
} shader_mosaic;

typedef struct shader_glyph_mosaic {
    float pitch;
    float follow;
} shader_glyph_mosaic;

static_assert(sizeof(shader_tube_display) == 844U && alignof(shader_tube_display) == 4U);
static_assert(sizeof(shader_tape_static) == 368U && alignof(shader_tape_static) == 16U);
static_assert(sizeof(shader_dither) == 20U && alignof(shader_dither) == 4U);
static_assert(sizeof(shader_mosaic) == 20U && alignof(shader_mosaic) == 4U);
static_assert(sizeof(shader_glyph_mosaic) == 8U && alignof(shader_glyph_mosaic) == 4U);
