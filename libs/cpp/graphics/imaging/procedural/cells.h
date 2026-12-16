#pragma once

#include "../../shading/fields.h"
#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Separation_code { separation_code_mono, separation_code_process } Separation_code;

typedef enum Glyph_coloring_code { glyph_coloring_code_input, glyph_coloring_code_text, glyph_coloring_code_per_cell } Glyph_coloring_code;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Mosaic_sites {
    float pitch;
    metal_noise_source_parameters cells;
    metal_seed_parameters seed;
} Mosaic_sites;

typedef struct Halftone_plates {
    metal_packed_float3x2 cyan;
    metal_packed_float3x2 magenta;
    metal_packed_float3x2 yellow;
    metal_packed_float3x2 key;
    packed_float3 luminance;
    float cross_onset;
    metal_spot_function_code spot;
    Separation_code separation;
} Halftone_plates;

typedef struct Glyph_tiles {
    packed_float3 luminance;
    Glyph_coloring_code coloring;
    float saturation;
    float jitter;
    uint32_t side;
    metal_seed_parameters seed;
} Glyph_tiles;

static_assert(sizeof(Mosaic_sites) == 120U && alignof(Mosaic_sites) == 4U);
static_assert(sizeof(Halftone_plates) == 120U && alignof(Halftone_plates) == 4U);
static_assert(sizeof(Glyph_tiles) == 40U && alignof(Glyph_tiles) == 4U);
static_assert(__builtin_offsetof(Mosaic_sites, seed) == 108U && __builtin_offsetof(Glyph_tiles, seed) == 28U);
static_assert(__builtin_offsetof(Halftone_plates, luminance) == 96U && __builtin_offsetof(Halftone_plates, separation) == 116U);
