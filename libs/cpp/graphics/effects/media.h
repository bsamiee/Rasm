#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#include "coverage.h"
#include "graphics/imaging/media/displays.h"
#include "graphics/imaging/media/tubes.h"
#include "graphics/imaging/media/video_signals.h"
#include "graphics/imaging/procedural/cells.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shader_tube_display {
    Display_view view;
    Display_tube tube;
} shader_tube_display;

typedef struct shader_tape_static {
    shader_varying dropouts;
    Video_path path;
} shader_tape_static;

typedef enum shader_threshold : uint32_t { shader_threshold_dispersed, shader_threshold_white, shader_threshold_blue, shader_threshold_mask } shader_threshold;

typedef struct shader_dither {
    shader_threshold threshold MEANING("Doubled matrix of dispersed dots, white or blue noise, or the picture bound with the view");
    float levels;
    float spread MEANING("Width of the threshold in steps between levels");
    uint32_t seed;
    uint32_t frame;
    uint32_t doublings MEANING("Doublings of the matrix of dispersed dots");
} shader_dither;

typedef struct shader_mosaic {
    float block;
    Mosaic_finish finish;
} shader_mosaic;

typedef struct shader_glyph_mosaic {
    float pitch;
    float follow;
    uint32_t tinted;
} shader_glyph_mosaic;

static_assert(sizeof(shader_tube_display) == 864U && alignof(shader_tube_display) == 4U);
static_assert(sizeof(shader_tape_static) == 368U && alignof(shader_tape_static) == 16U);
static_assert(sizeof(shader_dither) == 24U && alignof(shader_dither) == 4U);
static_assert(sizeof(shader_mosaic) == 20U && alignof(shader_mosaic) == 4U);
static_assert(sizeof(shader_glyph_mosaic) == 12U && alignof(shader_glyph_mosaic) == 4U);
