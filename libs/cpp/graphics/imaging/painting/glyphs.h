#pragma once

#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#ifndef __METAL_VERSION__
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_glyph_areas = 4, imaging_glyph_side = 2048 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Glyph_coloring_code : uint32_t {
    glyph_coloring_code_input MEANING("Each character in the mean color of its cell"),
    glyph_coloring_code_text MEANING("Every character in the color of the text"),
    glyph_coloring_code_per_cell MEANING("A color drawn for each cell")
} Glyph_coloring_code;

typedef struct Glyph_alignment {
    packed_float3 luminance;
    float follow;
} Glyph_alignment;

typedef struct Glyph_tiles {
    packed_float3 luminance;
    Glyph_coloring_code coloring;
    float saturation;
    float jitter;
    uint32_t side;
    metal_seed_parameters seed;
    metal_table_texture alignment;
} Glyph_tiles;

typedef struct imaging_glyph_page {
    packed_float4 text MEANING("Linear color of the characters, and in alpha their share over the paper");
    packed_float4 paper MEANING("Linear color behind them, and in alpha its share over the picture");
    packed_float3 luminance MEANING("Share of each primary in the light of a color");
    Glyph_coloring_code coloring;
    float saturation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Saturation of colors drawn for each cell, 0 for grays");
    float jitter PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Span of the draw added to the tone of a cell before it takes a character") USUAL(0.0F, 0.3F);
    float shaping PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Weight of where a character holds its ink beside how much it holds. 0 chooses by ink alone. An even cell chooses by ink at any weight")
        USUAL(0.0F, 4.0F);
    float evenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 matches the ink of a character to the tone. 1 spreads the tones evenly over the characters");
    float follow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the angle of an edge by which characters turn");
    packed_float2 cell MEANING("Width and height of a cell in shares of the shorter side");
    uint32_t side MEANING("Texels along a side of the square tile each character has in the sheet");
    uint32_t count MEANING("Characters in the sheet, row by row");
    uint32_t areas PARAMETER(parameter_unit_one, 1.0F, 4.0F, "Parts along a side of a cell in which the ink of character and picture are compared");
    metal_seed_parameters seed;
    metal_grid_origin origin MEANING("Pixel of the whole page at the first pixel of this one");
    uint32_t width MEANING("Pixels of the whole page where this one is a part of it, 0 where it is all of it. A part takes the characters and inks that the whole was set in at any size");
    uint32_t height;
} imaging_glyph_page;

typedef enum __attribute__((enum_extensibility(closed))) imaging_glyph_role : uint32_t {
    imaging_glyph_role_picture MEANING("Picture to redraw, premultiplied linear light"),
    imaging_glyph_role_sheet MEANING("Coverage of the characters in alpha, each in a square tile, row by row"),
    imaging_glyph_role_choices MEANING("Number of the character of each cell from 0, then the direction it is turned to"),
    imaging_glyph_role_inks MEANING("Linear color each cell is printed in, and in alpha its share over the paper"),
    imaging_glyph_role_shown MEANING("The finished page, premultiplied with the coverage of the picture")
} imaging_glyph_role;

static_assert(sizeof(Glyph_alignment) == 16U && alignof(Glyph_alignment) == 4U);
static_assert(sizeof(Glyph_tiles) == 48U && alignof(Glyph_tiles) == 8U);
static_assert(__builtin_offsetof(Glyph_tiles, seed) == 28U);
static_assert(sizeof(imaging_glyph_page) == 116U && alignof(imaging_glyph_page) == 4U);
static_assert(__builtin_offsetof(imaging_glyph_page, cell) == 68U && __builtin_offsetof(imaging_glyph_page, origin) == 100U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
[[gnu::nothrow]] size_t imaging_glyph_plan(
    const imaging_glyph_page* _Nonnull page, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
