#pragma once

#include "../../shading/aperture.h"
#include "../../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct metal_bokeh_gather_parameters {
    metal_iris_parameters iris;
    float fringe;
    float cap;
    packed_float4 channel_scale;
} metal_bokeh_gather_parameters;

typedef struct metal_spread_bokeh_parameters {
    metal_iris_parameters iris;
    float fringe;
    packed_float4 radii;
} metal_spread_bokeh_parameters;

static_assert(sizeof(metal_bokeh_gather_parameters) == 48U && alignof(metal_bokeh_gather_parameters) == 4U);
static_assert(__builtin_offsetof(metal_bokeh_gather_parameters, channel_scale) == 32U);
static_assert(sizeof(metal_spread_bokeh_parameters) == 44U && alignof(metal_spread_bokeh_parameters) == 4U);
