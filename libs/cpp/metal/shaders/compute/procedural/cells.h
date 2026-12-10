#pragma once

#include "metal/shaders/shared/fields.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/noise.h"
#include "metal/shaders/shared/shader_types.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Separation_code {
    separation_code_mono,
    separation_code_process,
} Separation_code;

typedef enum Glyph_coloring_code {
    glyph_coloring_code_input,
    glyph_coloring_code_text,
    glyph_coloring_code_per_cell,
} Glyph_coloring_code;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Mosaic_sites {
    float pitch;
    rasm_metal_noise_source_parameters cells;
    rasm_metal_seed_parameters seed;
} Mosaic_sites;

typedef struct Halftone_plates {
    rasm_metal_packed_float3x2 cyan;
    rasm_metal_packed_float3x2 magenta;
    rasm_metal_packed_float3x2 yellow;
    rasm_metal_packed_float3x2 key;
    packed_float3 luminance;
    float cross_onset;
    rasm_metal_spot_function_code spot;
    Separation_code separation;
} Halftone_plates;

typedef struct Glyph_tiles {
    packed_float3 luminance;
    Glyph_coloring_code coloring;
    float saturation;
    float jitter;
    uint32_t columns;
    rasm_metal_seed_parameters seed;
} Glyph_tiles;
