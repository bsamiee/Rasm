#include <metal_stdlib>

#include "domain.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "sky_view.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void relief_sky_view(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(1)]],
    constant Relief_sky_view& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const float height = heights.read(pixel).r;
    const auto sampled = [&](const float2 offset, const float level) { return domain_sample(heights, domain, shading::sample_position(pixel) + offset, level).r; };
    const float4 sky = sky_view(surface_slope(heights, domain, pixel), settings.slices, [&](const float2 along, const float tangent) {
        return horizon_slope(sampled, float2(domain.texel_size), settings, height, along, tangent);
    });
    output.write(float4(raster_up(sky.xyz), sky.w), pixel);
}
