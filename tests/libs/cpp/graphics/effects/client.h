#pragma once

#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Client_reading {
    float exposure;
} Client_reading;

typedef struct Client_flood {
    packed_float4 light;
} Client_flood;
