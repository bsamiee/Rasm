#pragma once

#include <ShaderTypes.h>

// --- [MODELS] --------------------------------------------------------------------------

typedef struct AcesTables {
    packed_float4x4 ReachToCone;
    packed_float4x4 ReachFromCone;
    packed_float4x4 LimitToCone;
    packed_float4x4 LimitFromCone;
    float Peak;
} AcesTables;

typedef struct AcesTerms {
    uint32_t Inverted;
    AcesTables Rendering;
    TableTexture Tables;
} AcesTerms;
