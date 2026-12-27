#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { hatch_most_layers = 16, hatch_most_across = 5, hatch_most_down = 17, hatch_most_ratio = 14 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Hatch_layer {
    float angle MEANING("Radians from the direction of the hand to the strokes of this layer");
    float spacing PARAMETER("px", 1.0F, INFINITY, "Distance between rows of strokes");
    float length PARAMETER("px", 1.0F, INFINITY, "Longest stroke, at most hatch_most_ratio times the spacing");
    float width PARAMETER("px", 0.0F, INFINITY, "Widest line a full tone draws, at most the spacing");
    float onset PARAMETER("1", 0.0F, 1.0F, "Darkness from which the layer is drawn");
    float softness PARAMETER("1", 0.0F, 1.0F, "Darkness past the onset over which its lines grow to their full width");
    float jitter PARAMETER("1", 0.0F, 1.0F, "Share of its cell in which a stroke starts away from the middle");
    float shortening PARAMETER("1", 0.0F, 1.0F, "Share of the length the shortest strokes lack") USUAL(0.3F, 0.6F);
    float thinning PARAMETER("1", 0.0F, 1.0F, "Share of the width the thinnest strokes lack") USUAL(0.2F, 0.5F);
    float taper PARAMETER("1", 0.0F, 1.0F, "Share of a stroke over which it narrows to its ends") USUAL(0.2F, 0.6F);
} Hatch_layer;

typedef struct Hatching {
    packed_float4 ink;
    packed_float4 paper;
    packed_float3 luminance;
    float angle MEANING("Direction of the hand in radians");
    float following PARAMETER("1", 0.0F, 1.0F, "Share in which strokes turn along the form. 0 reads no structure");
    uint32_t layers PARAMETER("1", 0, hatch_most_layers, "Layers bound");
    uint32_t seed;
} Hatching;

static_assert(sizeof(Hatch_layer) == 40U && alignof(Hatch_layer) == 4U);
static_assert(sizeof(Hatching) == 60U && alignof(Hatching) == 4U);
