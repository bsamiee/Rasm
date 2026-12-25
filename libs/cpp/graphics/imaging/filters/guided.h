#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Guide_light {
    packed_float3 luminance MEANING("Share of each channel in the guide's luminance");
    uint32_t external MEANING("1 takes edges from a second picture");
} Guide_light;

typedef struct Guided_average {
    uint32_t radius MEANING("Half width of the window in texels of the reduced picture");
    uint32_t column MEANING("0 averages rows, 1 columns");
    float tolerance MEANING("Variance of the guide below which it counts as flat. 0 averages alone, more fits the lines");
} Guided_average;

static_assert(sizeof(Guide_light) == 16U && alignof(Guide_light) == 4U);
static_assert(sizeof(Guided_average) == 12U && alignof(Guided_average) == 4U);
