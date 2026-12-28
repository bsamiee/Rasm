#pragma once

#include "graphics/imaging/analysis/stripes.h"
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

typedef enum __attribute__((enum_extensibility(closed))) imaging_glyph_coloring : uint32_t {
    imaging_glyph_coloring_input MEANING("Each character in the mean color of its cell"),
    imaging_glyph_coloring_text MEANING("Every character in the color of the text"),
    imaging_glyph_coloring_per_cell MEANING("A color drawn for each cell")
} imaging_glyph_coloring;

typedef struct imaging_glyph_page {
    packed_float3 text COLOR("Linear color of the characters");
    float inking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a character over the paper, whatever its color");
    packed_float3 paper COLOR("Linear color behind them");
    float covering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the paper over the picture");
    packed_float3 luminance SUPPLIED("Share of each primary in the light of a color");
    imaging_glyph_coloring coloring;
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
    uint32_t weights SUPPLIED(
        "Weights the sheet holds its characters in, all of them in one weight and then all in the next, from which a cell of a text takes the one its light asks for. 0 counts as 1");
    uint32_t letters SUPPLIED("Letters of the text");
    uint32_t areas PARAMETER(parameter_unit_one, 1.0F, 4.0F, "Parts along a side of a cell in which the ink of character and picture are compared");
    shading_random_seed seed;
    shading_kernel_origin texels SUPPLIED(
        "Texels across and down the picture of cells laid before. For a page without rows its cells across and down, which the plan counts where this is 0. A part states "
        "those of the whole, the size of its choices");
    shading_kernel_origin origin SUPPLIED("Pixel of the whole page at the first pixel of this one");
    shading_kernel_origin whole SUPPLIED(
        "Pixels of the whole page where this one is a part of it, 0 where it is all of it. A part takes the characters and inks, and any cells and contours, that the whole was set in at any size");
    imaging_course course MEANING("What rows of characters follow. Without following, turn, stagger or detail they stand in a grid");
    imaging_rows rows MEANING("How rows lie on the form and close up over detail");
} imaging_glyph_page;

typedef enum __attribute__((enum_extensibility(open))) imaging_glyph_role : uint32_t {
    imaging_glyph_role_picture MEANING("Picture to redraw, premultiplied linear light"),
    imaging_glyph_role_sheet MEANING("Coverage of the characters in alpha, each in a square tile, row by row"),
    imaging_glyph_role_choices MEANING("Number of the character of each cell from 0, then the direction it is turned to from its row, and 0 in the fourth lane for a cell left empty"),
    imaging_glyph_role_inks MEANING("Linear color each cell is printed in, and in alpha its share over the paper"),
    imaging_glyph_role_shown MEANING("The finished page, premultiplied with the coverage of the picture"),
    imaging_glyph_role_cells MEANING("Cells laid along rows, an imaging_site in each texel, to be moved, turned, cut to another size or left out by hand"),
    imaging_glyph_role_contours MEANING("The nearest point of a contour that rows stop at, as imaging_mosaic_role_contours holds it"),
    imaging_glyph_role_rows MEANING("Rows and their waves, kept from frame to frame"),
    imaging_glyph_role_detail MEANING("Where cells shrink, weighed by the tone of the rows"),
    imaging_glyph_role_text MEANING("Letters of a text in reading order, a texel for each, row by row, with the number of its character from 0 in red. Cells take them along each row, line after "
                                    "line, and begin again where the text ends. A line that comes into view later in a clip goes on after the last letter shown, and letters that come in before one "
                                    "that stays lead up to it. A number past the characters leaves its cell empty"),
    imaging_glyph_role_places MEANING("Place in the text of the letter in each cell, from 1, and the key of the cell, kept from frame to frame so that letters stay on what moves"),
    imaging_glyph_role_guides MEANING("What the rows follow, a role for each imaging_guide in its order")
} imaging_glyph_role;

static_assert(sizeof(imaging_glyph_page) == 236U && alignof(imaging_glyph_page) == 4U);
static_assert(__builtin_offsetof(imaging_glyph_page, size) == 68U && __builtin_offsetof(imaging_glyph_page, origin) == 116U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
[[gnu::nothrow]] size_t imaging_glyph_plan(
    const imaging_glyph_page* _Nonnull page, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
