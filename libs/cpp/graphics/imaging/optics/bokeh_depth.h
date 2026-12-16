#pragma once

#include "../../shading/primitives.h"
#include "../../shading/varying.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Bokeh_depth_parameters {
    metal_varying_parameters radius_scale;
    float focus_distance;
    float focus_distance_residual;
    float cap;
    uint32_t pad;
} Bokeh_depth_parameters;

static_assert(sizeof(Bokeh_depth_parameters) == 32U && alignof(Bokeh_depth_parameters) == 8U);
static_assert(__builtin_offsetof(Bokeh_depth_parameters, radius_scale) == 0U && __builtin_offsetof(Bokeh_depth_parameters, focus_distance) == 16U);
static_assert(__builtin_offsetof(Bokeh_depth_parameters, cap) == 24U && __builtin_offsetof(Bokeh_depth_parameters, pad) == 28U);
