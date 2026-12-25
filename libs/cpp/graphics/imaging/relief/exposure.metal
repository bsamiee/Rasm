#include <metal_stdlib>

#include "graphics/imaging/relief/exposure.h"
#include "graphics/shading/grid.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void relief_exposure(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(1)]],
    constant Relief_exposure& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const float2 at = shading::sample_position(pixel);
    const float height = heights.read(pixel).r;
    const float4 sky = sky_exposure(
        surface_slope(heights, domain, pixel), settings.slices, [&](const float2 along, const float tangent) { return horizon_slope(heights, domain, settings, at, height, along, tangent); });
    output.write(float4(raster_up(sky.xyz), sky.w), pixel);
}

[[kernel]] void relief_curvature(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(1)]],
    constant Relief_curvature& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const auto [convexity, axis] = principal_curvature(relief_dual(heights, domain, shading::sample_position(pixel), settings.radius), domain.texel_size);
    output.write(float4(convexity, axis), pixel);
}
