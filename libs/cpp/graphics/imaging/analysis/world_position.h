#pragma once

#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct World_position_parameters {
    rasm_metal_camera_parameters camera;
    rasm_metal_packed_float4x4 axes;
} World_position_parameters;
