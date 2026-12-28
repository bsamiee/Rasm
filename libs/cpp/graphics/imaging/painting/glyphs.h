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
    packed_float3 text COLOR("Linear color of the characters");
    float inking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a character over the paper, whatever its color");
    packed_float3 paper COLOR("Linear color behind them");
    float covering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the paper over the picture");
    packed_float3 luminance SUPPLIED("Share of each primary in the light of a color");
    Glyph_coloring_code coloring;
    float saturation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Saturation of colors drawn for each cell, 0 for grays");
    float jitter PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Span of the draw added to the tone of a cell before it takes a character") USUAL(0.0F, 0.3F);
    float shaping PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Weight of where a character holds its ink beside how much it holds. 0 chooses by ink alone. An even cell chooses by ink at any weight")
        USUAL(0.0F, 4.0F);
    float evenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 matches the ink of a character to the tone. 1 spreads the tones evenly over the characters");
    float follow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the angle of an edge by which characters turn");
    float size PARAMETER(parameter_unit_short_side, 0.0F, 8.0F, "Height of a cell") USUAL(0.005F, 0.08F);
    float aspect PARAMETER(parameter_unit_one, 0.0625F, 16.0F, "Width of a cell over its height") USUAL(0.5F, 1.0F);
    uint32_t side SUPPLIED("Texels along a side of the square tile each character has in the sheet");
    uint32_t count SUPPLIED("Characters in the sheet, row by row");
    uint32_t areas PARAMETER(parameter_unit_one, 1.0F, 4.0F, "Parts along a side of a cell in which the ink of character and picture are compared");
    metal_seed_parameters seed;
    metal_grid_origin origin SUPPLIED("Pixel of the whole page at the first pixel of this one");
    metal_grid_origin whole SUPPLIED("Pixels of the whole page where this one is a part of it, 0 where it is all of it. A part takes the characters and inks that the whole was set in at any size");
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
static_assert(__builtin_offsetof(imaging_glyph_page, size) == 68U && __builtin_offsetof(imaging_glyph_page, origin) == 100U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
[[gnu::nothrow]] size_t imaging_glyph_plan(
    const imaging_glyph_page* _Nonnull page, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
