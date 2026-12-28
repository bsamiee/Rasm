#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum imaging_paint_brush_limit : uint32_t { imaging_paint_brush_limit_reach = 3U, imaging_paint_brush_limit_side = 7U, imaging_paint_brush_limit_margin = 1U } imaging_paint_brush_limit;

typedef struct imaging_paint_brush {
    packed_float4 mix MEANING("Share of each of the palette's pigments in the paint of a brush that follows a drawing. A brush that paints a picture mixes its own for each stroke")[2];
    float width PARAMETER(parameter_unit_meter, 1.0e-4F, 0.5F, "Width of the mark under full pressure") USUAL(5.0e-4F, 0.05F);
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of wet paint a full brush lays, 0 for a clean brush that only moves what lies there") USUAL(2.0e-5F, 1.5e-3F);
    float pigment PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Volume of pigment in that wet paint. A palette that does not cover thins it by itself where it paints a picture") USUAL(0.005F, 0.4F);
    float spending PARAMETER(parameter_unit_meter, 1.0e-4F, 100.0F, "Distance over which a full brush empties to a third. A nearly empty one catches the high tooth alone") USUAL(0.02F, 1.0F);
    float bristle PARAMETER(parameter_unit_meter, 1.0e-5F, 0.05F, "Distance between bristles") USUAL(1.0e-4F, 1.0e-3F);
    float furrow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the film the bristles plough into ridges") USUAL(0.1F, 0.7F);
    float bead PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Paint pushed up at the sides of the mark, over the film") USUAL(0.0F, 1.5F);
    float streaking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which the load differs from bristle to bristle") USUAL(0.0F, 0.6F);
    float lifting PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Pressure at which the last bristle comes down. A light touch below it paints with some of them") USUAL(0.0F, 0.7F);
    packed_float2 pickup MEANING("Share of the wet paint under it the brush takes up, 0 to 1, under the lightest touch and under full pressure");
    packed_float2 mingling MEANING("Share of what it took up that it lays down again in its mark, 0 to 1, under the lightest touch and under full pressure");
    float carrying PARAMETER(parameter_unit_meter, 1.0e-4F, 10.0F, "Distance over which it keeps what it took up") USUAL(2.0e-3F, 0.1F);
    float stacking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the paint below that the mark covers without mixing, 0 for a wash and 1 for stiff paint");
    float length PARAMETER(parameter_unit_one, 1.0F, 16.0F, "Longest stroke that paints a picture, over the width") USUAL(3.0F, 8.0F);
    float spacing PARAMETER(parameter_unit_one, 0.25F, 8.0F, "Distance between strokes that paint a picture, over the width, and never under a sixth of their length") USUAL(0.6F, 1.5F);
    float tolerance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Difference in color from the picture below which a place is left alone, in Oklab. 0 covers everything") USUAL(0.0F, 0.12F);
    float angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction of the hand where the picture has no form of its own");
    float following PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share in which strokes turn along the form of the picture");
    float swing PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Largest turn of a stroke from that direction") USUAL(0.0F, 0.6F);
    packed_float3 variation MEANING("Largest change of lightness, of chroma as a share and of hue in radians from stroke to stroke");
    uint32_t refill PARAMETER(parameter_unit_one, 1.0F, 64.0F, "Strokes painted before the brush is loaded again") USUAL(1.0F, 8.0F);
    float dirt PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the last stroke's color still in the brush when it starts the next one");
    uint32_t seed MEANING("Draw of the hand");
} imaging_paint_brush;

static_assert(sizeof(imaging_paint_brush) == 140U && alignof(imaging_paint_brush) == 4U);
