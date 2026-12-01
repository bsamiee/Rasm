#pragma once

#include <Grading.h>
#include <ShaderTypes.h>

// --- [MODELS] --------------------------------------------------------------------------

typedef struct SpansTerms {
    packed_float3 Axis;
    GradingStyleTerms Style;
    packed_float3 Luminance;
    float Low;
    float High;
    uint32_t Descending;
} SpansTerms;
