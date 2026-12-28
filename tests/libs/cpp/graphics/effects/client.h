#pragma once

#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Client_gain {
    float gain;
} Client_gain;

typedef struct Client_reading {
    float exposure;
} Client_reading;

typedef struct Client_flood {
    packed_float4 light;
} Client_flood;

typedef struct Client_added {
    float light;
} Client_added;

typedef struct Client_shift {
    packed_float2 travel;
} Client_shift;

typedef struct Client_blur {
    packed_float2 along;
    packed_float2 across;
} Client_blur;
