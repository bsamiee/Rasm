#pragma once

#include "../../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Bokeh_depth_parameters {
    float focus_distance;
    float focus_distance_residual;
    float radius_scale;
    float cap;
} Bokeh_depth_parameters;
