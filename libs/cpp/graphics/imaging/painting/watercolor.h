#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "region_mask.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Watercolor {
    packed_float3 luminance;
    float edge_least MEANING("Change of lightness across a pixel at which pigment starts to gather");
    float edge_most MEANING("Change of lightness across a pixel at which it gathers fully");
    float edge_darkening PARAMETER("1", 0.0F, INFINITY, "Pigment added where a wash ends") USUAL(0.0F, 2.0F);
    float bleed PARAMETER("px", 0.0F, INFINITY, "Farthest the paint wanders from its place");
    float granulation PARAMETER("1", 0.0F, INFINITY, "Pigment added in the valleys of the paper and taken from its peaks") USUAL(0.0F, 2.0F);
    float bloom PARAMETER("1", 0.0F, INFINITY, "Unevenness of the pigment along the end of a wash") USUAL(0.0F, 2.0F);
    float scale PARAMETER("px", 1.0F, INFINITY, "Size of the waves by which the paint wanders and blooms");
    float paper_repeat MEANING("Times the paper repeats across the picture");
    float paper_angle MEANING("Turn of the paper in radians");
    uint32_t seed;
} Watercolor;

static_assert(sizeof(Watercolor) == 52U && alignof(Watercolor) == 4U);
