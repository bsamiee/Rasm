#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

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

static_assert(sizeof(Overlay) == 112U && alignof(Overlay) == 8U);
static_assert(__builtin_offsetof(Overlay, luminance) == 32U && __builtin_offsetof(Overlay, hatch_wave) == 104U);
