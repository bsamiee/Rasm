#include <metal_stdlib>

#include "graphics/imaging/optics/bokeh_depth.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] auto bokeh_depth(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const Bokeh_depth_parameters parameters = parameters_of<Bokeh_depth_parameters>(step);
    const float relative = metal::isinf(color.r) ? 1.0F : ((color.r - parameters.focus_distance) - parameters.focus_distance_residual) / color.r;
    return float4(float3(metal::clamp(parameters.radius_scale * relative, -parameters.cap, parameters.cap)), 1.0F);
}
