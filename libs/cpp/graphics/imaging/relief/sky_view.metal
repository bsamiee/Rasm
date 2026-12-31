#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"

#include "domain.h"
#include "sky_view.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[host_name("imaging_relief_sky_view")]] [[kernel]] void relief_sky_view(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(1)]],
    metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(3)]],
    constant imaging_relief_sky_view& settings [[buffer(0)]],
    constant imaging_relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const imaging_relief_domain own = domain_at(domain, positions, charts, pixel);
    const float height = heights.read(pixel).r;
    const auto sampled = [&](const float2 offset, const float level) { return domain_sample(heights, own, graphics::shading::sample_position(pixel) + offset, level).r; };
    const float4 sky = sky_view(surface_slope(heights, own, pixel, height), settings.slices, [&](const float2 along, const float tangent) {
        return horizon_slope(sampled, float2(own.texel_size), settings, height, along, tangent);
    });
    output.write(float4(raster_up(sky.xyz), sky.w), pixel);
}
