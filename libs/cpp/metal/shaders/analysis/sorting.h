#pragma once

#include "metal/shaders/color/grading.h"
#include "metal/shaders/shared/shader_types.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct SpansParameters {
    packed_float3 Axis;
    GradingStyleParameters Style;
    packed_float3 Luminance;
    float Low;
    float High;
    uint32_t Descending;
} SpansParameters;
