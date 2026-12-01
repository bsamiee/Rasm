#pragma once

#include <ShaderTypes.h>

// --- [MODELS] --------------------------------------------------------------------------

typedef struct GamutCompressionTerms {
    packed_float3 Threshold;
    packed_float3 Limit;
    float Power;
    uint32_t Inverted;
} GamutCompressionTerms;
