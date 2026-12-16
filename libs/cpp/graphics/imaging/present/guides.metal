#include <metal_stdlib>

#include "graphics/imaging/present/guides.h"
#include "graphics/shading/primitives.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void depth_meters(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> distances [[texture(1)]],
    constant Depth_meters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float distance = distances.read(position).r;
    output.write(float4(float3(distance < 1e10F ? distance * parameters.meters : INFINITY), 1.0F), position);
}

[[kernel]] void unit_normals(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> sums [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    const float3 sum = sums.read(position).rgb;
    const float3 magnitude = metal::abs(sum);
    const float scale = metal::max3(magnitude.x, magnitude.y, magnitude.z);
    const float3 normal = scale > 0.0F ? safe_normalize(sum / scale) : float3(0.0F);
    output.write(float4(normal, 1.0F), position);
}
