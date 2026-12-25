#include <metal_stdlib>

#include "graphics/shading/grid.h"
#include "graphics/imaging/relief/exposure.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void relief_exposure(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(1)]],
    constant Relief_exposure& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const float2 at = shading::sample_position(pixel);
    const float height = heights.read(pixel).r;
    const float4 sky = sky_exposure(surface_slope(heights, settings.domain, pixel), settings.slices, [&](const float2 along, const float tangent) {
        return horizon_slope(heights, settings, at, height, along, tangent);
    });
    output.write(float4(raster_up(sky.xyz), sky.w), pixel);
}

[[kernel]] void relief_curvature(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(1)]],
    metal::texture2d<float, metal::access::write> curvature [[texture(2)]],
    constant Relief_curvature& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const auto [convexity, axis] = principal_curvature(relief_dual(heights, settings.domain, shading::sample_position(pixel), settings.radius), settings.domain.texel_size);
    output.write(landforms(settings.radius * convexity), pixel);
    metal::is_null_texture(curvature) ? void() : curvature.write(float4(convexity, axis), pixel);
}

[[kernel]] void relief_doses(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> landforms [[texture(1)]],
    metal::texture2d<float, metal::access::read> exposures [[texture(2)]],
    metal::texture2d<float, metal::access::read> normals [[texture(3)]],
    constant Relief_doses& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const auto read = [&](const auto image, const float4 absent) { return metal::is_null_texture(image) ? absent : image.read(pixel); };
    const float4 shapes = read(landforms, float4(0.0F));
    const float3 normal = read(normals, float4(0.0F, 0.0F, 1.0F, 1.0F)).xyz;
    const float visibility = read(exposures, float4(1.0F)).w;
    const auto covered = [&](const uint index) { return dose_coverage(settings.doses[index], shapes, normal, visibility); };
    output.write(float4(covered(0U), covered(1U), covered(2U), covered(3U)), pixel);
}
