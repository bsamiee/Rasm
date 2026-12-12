#pragma once

#include "../../shading/aperture.h"
#include "../../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_metal_bokeh_gather_parameters {
    rasm_metal_iris_parameters iris;
    float fringe;
    float cap;
} rasm_metal_bokeh_gather_parameters;

typedef struct rasm_metal_spread_bokeh_parameters {
    rasm_metal_iris_parameters iris;
    float fringe;
    packed_float4 radii;
} rasm_metal_spread_bokeh_parameters;

static_assert(sizeof(rasm_metal_bokeh_gather_parameters) == 32U, "rasm_metal_bokeh_gather_parameters size");
static_assert(alignof(rasm_metal_bokeh_gather_parameters) == 4U, "rasm_metal_bokeh_gather_parameters alignment");
static_assert(__builtin_offsetof(rasm_metal_bokeh_gather_parameters, fringe) == 24U, "rasm_metal_bokeh_gather_parameters.fringe offset");
static_assert(__builtin_offsetof(rasm_metal_bokeh_gather_parameters, cap) == 28U, "rasm_metal_bokeh_gather_parameters.cap offset");
static_assert(sizeof(rasm_metal_spread_bokeh_parameters) == 44U, "rasm_metal_spread_bokeh_parameters size");
static_assert(alignof(rasm_metal_spread_bokeh_parameters) == 4U, "rasm_metal_spread_bokeh_parameters alignment");
static_assert(__builtin_offsetof(rasm_metal_spread_bokeh_parameters, fringe) == 24U, "rasm_metal_spread_bokeh_parameters.fringe offset");
static_assert(__builtin_offsetof(rasm_metal_spread_bokeh_parameters, radii) == 28U, "rasm_metal_spread_bokeh_parameters.radii offset");
