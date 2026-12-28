#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#include "coverage.h"
#include "graphics/imaging/painting/mosaics.h"
#include "graphics/imaging/video/displays.h"
#include "graphics/imaging/video/tubes.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shader_tube_display {
    Display_view view;
    Display_tube tube;
} shader_tube_display;

typedef struct shader_mosaic {
    float block;
    Mosaic_finish finish;
} shader_mosaic;

typedef struct shader_glyph_mosaic {
    float pitch;
    float follow;
    uint32_t tinted;
} shader_glyph_mosaic;

static_assert(sizeof(shader_tube_display) == 940U && alignof(shader_tube_display) == 4U);
static_assert(sizeof(shader_mosaic) == 20U && alignof(shader_mosaic) == 4U);
static_assert(sizeof(shader_glyph_mosaic) == 12U && alignof(shader_glyph_mosaic) == 4U);
