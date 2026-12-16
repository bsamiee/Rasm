#pragma once

#include "../../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Edge_source_luma_parameters {
    packed_float3 luminance;
} Edge_source_luma_parameters;

static_assert(sizeof(Edge_source_luma_parameters) == 12U && alignof(Edge_source_luma_parameters) == 4U);
