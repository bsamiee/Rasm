#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Bokeh_depth_parameters {
    float focus_distance;
    float focus_distance_residual;
    float radius_scale;
    float cap;
} Bokeh_depth_parameters;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto bokeh_depth_applied(const float depth, const Bokeh_depth_parameters parameters) -> float {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const float relative = metal::isinf(depth) ? 1.0F : ((depth - parameters.focus_distance) - parameters.focus_distance_residual) / depth;
    return metal::clamp(parameters.radius_scale * relative, -parameters.cap, parameters.cap);
}
#endif
