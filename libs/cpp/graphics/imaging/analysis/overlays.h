#pragma once

#include "graphics/imaging/color/luminance.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct imaging_overlay {
#ifdef __METAL_VERSION__
    metal::texture2d<float, metal::access::sample> field;
#else
    metal_table_texture field MEANING("Picture, mask or depth read for its level, at any size");
#endif
    metal_table_texture above MEANING("Ink of the lines above the origin");
    metal_table_texture below MEANING("Ink of the line at the origin and of those below it");
    metal_table_texture hatch MEANING("Ink of the hatch");
    metal_table_texture scale MEANING("Row of inks, each for an equal span of levels from the low end of the scale to the high end. None colors nothing");
    metal_pixel_alpha alpha MEANING("How the field holds color");
    imaging_measure measure MEANING("What of the field is its level");
    Light_weights light;
    float reference MEANING("Value at level 0, from where levels count in stops, or 0 to take the measure as the level");
    uint32_t detail MEANING("1 to take as the level how far the measure changes across a pixel, which finds what is in focus");
    float origin MEANING("Level of the first line");
    float spacing MEANING("Levels from line to line, 0 for the first line alone");
    float origin_width MEANING("Pixels of the line at the origin");
    float line_width MEANING("Pixels of the others");
    float above_opacity;
    float below_opacity;
    float kept_from MEANING("Level from which the picture stays as it is");
    float saturation MEANING("Color the picture keeps below that level");
    float dim MEANING("Light it keeps there");
    float hatched_from MEANING("Level from which the hatch is drawn");
    float hatched_span MEANING("Levels it covers from there, 0 for all above");
    float hatch_opacity;
    float hatch_phase MEANING("Offset as a share of one repeat");
    float hatch_duty MEANING("Filled share of each repeat");
    float hatch_filter MEANING("Pixels over which the hatch is averaged");
    packed_float2 hatch_wave MEANING("Repeats for each pixel to the right and down");
    float scale_low MEANING("Level where the first ink of the scale starts");
    float scale_high MEANING("Level where the last one ends");
    float scale_opacity;
} imaging_overlay;

typedef struct Overlay {
#ifdef __METAL_VERSION__
    metal::texture2d<float, metal::access::sample> field;
#else
    metal_table_texture field MEANING("Light or a mask over the picture, at any size");
#endif
    metal_table_texture above MEANING("Ink of the lines above the origin");
    metal_table_texture below MEANING("Ink of the line at the origin and of those below it");
    metal_table_texture hatch MEANING("Ink of the hatch");
    packed_float3 luminance;
    float reference MEANING("Light at level 0, from where levels count in stops, or 0 to take the red channel as the level");
    float origin MEANING("Level of the first line");
    float spacing MEANING("Levels from line to line, 0 for the first line alone");
    float origin_width MEANING("Pixels of the line at the origin");
    float line_width MEANING("Pixels of the others");
    float above_opacity;
    float below_opacity;
    float kept_from MEANING("Level from which the picture stays as it is");
    float saturation MEANING("Color the picture keeps below that level");
    float dim MEANING("Light it keeps there");
    float hatched_from MEANING("Level from which the hatch is drawn");
    float hatch_opacity;
    float hatch_phase MEANING("Offset as a share of one repeat");
    float hatch_duty MEANING("Filled share of each repeat");
    float hatch_filter MEANING("Pixels over which the hatch is averaged");
    packed_float2 hatch_wave MEANING("Repeats for each pixel to the right and down");
} Overlay;

static_assert(sizeof(imaging_overlay) == 152U && alignof(imaging_overlay) == 8U);
static_assert(__builtin_offsetof(imaging_overlay, light) == 48U && __builtin_offsetof(imaging_overlay, hatch_wave) == 128U);
static_assert(sizeof(Overlay) == 112U && alignof(Overlay) == 8U);
static_assert(__builtin_offsetof(Overlay, luminance) == 32U && __builtin_offsetof(Overlay, hatch_wave) == 104U);
