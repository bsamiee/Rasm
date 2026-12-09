#pragma once

#include <ShaderTypes.h>

#include "../color/Grading.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct SpansParameters {
    packed_float3 Axis;
    GradingStyleParameters Style;
    packed_float3 Luminance;
    float Low;
    float High;
    uint32_t Descending;
} SpansParameters;
