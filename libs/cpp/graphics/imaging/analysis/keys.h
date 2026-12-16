#pragma once

#include "../../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Sky_key {
    packed_float3 luminance;
    float band;
    float below;
    float above;
} Sky_key;

typedef struct Sky_sweep {
    uint32_t axis;
} Sky_sweep;

typedef struct Peak_key {
    packed_float3 luminance;
    float stops;
    float within;
} Peak_key;

static_assert(sizeof(Sky_key) == 24U && alignof(Sky_key) == 4U);
static_assert(sizeof(Sky_sweep) == 4U && alignof(Sky_sweep) == 4U);
static_assert(sizeof(Peak_key) == 20U && alignof(Peak_key) == 4U);
