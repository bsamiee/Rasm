#pragma once

#include "../../shading/aperture.h"
#include "../../shading/primitives.h"
#include "../../shading/sampling.h"
#include "../../shading/varying.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Bokeh_depth_parameters {
    metal_varying_parameters radius_scale;
    float focus_distance;
    float focus_distance_residual;
    float cap;
    uint32_t pad;
} Bokeh_depth_parameters;

typedef struct metal_bokeh_gather_parameters {
    metal_iris_parameters iris;
    float fringe;
    float cap;
    packed_float4 channel_scale;
    float cat_eye;
    float swirl;
    float highlights;
    metal_wrap_mode_code border;
    metal_table_texture depth;
} metal_bokeh_gather_parameters;

typedef struct metal_spread_bokeh_parameters {
    metal_iris_parameters iris;
    float fringe;
    packed_float4 radii;
} metal_spread_bokeh_parameters;

static_assert(sizeof(Bokeh_depth_parameters) == 32U && alignof(Bokeh_depth_parameters) == 8U);
static_assert(__builtin_offsetof(Bokeh_depth_parameters, radius_scale) == 0U && __builtin_offsetof(Bokeh_depth_parameters, focus_distance) == 16U);
static_assert(__builtin_offsetof(Bokeh_depth_parameters, cap) == 24U && __builtin_offsetof(Bokeh_depth_parameters, pad) == 28U);
static_assert(sizeof(metal_bokeh_gather_parameters) == 72U && alignof(metal_bokeh_gather_parameters) == 8U);
static_assert(__builtin_offsetof(metal_bokeh_gather_parameters, channel_scale) == 32U && __builtin_offsetof(metal_bokeh_gather_parameters, depth) == 64U);
static_assert(sizeof(metal_spread_bokeh_parameters) == 44U && alignof(metal_spread_bokeh_parameters) == 4U);
