#include "graphics/imaging/optics/bokeh_depth.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] auto bokeh_depth(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(float3(bokeh_depth_applied(color.r, parameters_of<Bokeh_depth_parameters>(step))), 1.0F);
}
