#pragma once

#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { tile_tone_threads = 1U << 10U, tile_tone_pixels = 1U << 27U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Tile_tones_parameters {
    packed_float3 luminance;
    uint32_t columns;
    uint32_t rows;
    float low;
    float high;
} Tile_tones_parameters;

static_assert(sizeof(Tile_tones_parameters) == 28U && alignof(Tile_tones_parameters) == 4U);
