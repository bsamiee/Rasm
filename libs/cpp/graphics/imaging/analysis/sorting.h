#pragma once

#include "../../shading/primitives.h"
#include "../color/grading.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Spans_parameters {
    packed_float3 axis;
    Grading_style_parameters style;
    packed_float3 luminance;
    float low;
    float high;
    uint32_t descending;
} Spans_parameters;
