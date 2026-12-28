#include <metal_stdlib>

#include "domain.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "heights.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void relief_curvature(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(1)]],
    constant Relief_curvature& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const auto [convexity, axis] = principal_curvature(relief_dual(heights, domain, shading::sample_position(pixel), settings.radius), domain.texel_size);
    output.write(float4(convexity, axis), pixel);
}
