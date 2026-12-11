#include "graphics/imaging/analysis/world_position.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] auto world_position(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const World_position_parameters parameters = parameters_of<World_position_parameters>(step);
    const float3 point = world_point(parameters.camera, float2(position) + 0.5F, color.r);
    return float4((transform(parameters.axes) * float4(point, 1.0F)).xyz, 1.0F);
}

[[stitchable]] auto reciprocal(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(float3(1.0F / color.r), 1.0F); }
