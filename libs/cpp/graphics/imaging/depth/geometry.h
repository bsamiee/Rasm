#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct World_position_parameters {
    shading_camera_pose camera;
    metal_packed_float4x4 axes;
} World_position_parameters;

static_assert(sizeof(World_position_parameters) == 200U && alignof(World_position_parameters) == 4U);
