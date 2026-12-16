#pragma once

#include "../../shading/primitives.h"
#include "../../shading/projections.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct World_position_parameters {
    metal_camera_parameters camera;
    metal_packed_float4x4 axes;
} World_position_parameters;

static_assert(sizeof(World_position_parameters) == 216U && alignof(World_position_parameters) == 4U);
