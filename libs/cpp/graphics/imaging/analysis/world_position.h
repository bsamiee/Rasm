#pragma once

#include "../../shading/primitives.h"
#include "../../shading/projections.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct World_position_parameters {
    rasm_metal_camera_parameters camera;
    rasm_metal_packed_float4x4 axes;
} World_position_parameters;

static_assert(sizeof(World_position_parameters) == 216U && alignof(World_position_parameters) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto world_position_applied(const float depth, const float2 pixel, const World_position_parameters parameters) -> float3 {
    const float3 point = world_point(parameters.camera, pixel, depth);
    return (transform(parameters.axes) * float4(point, 1.0F)).xyz;
}
#endif
