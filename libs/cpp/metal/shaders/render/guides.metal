#include <metal_stdlib>

#include "metal/shaders/render/guides.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constant float background = 1e10F;

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void depth_meters(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                             metal::texture2d<float, metal::access::read> distances [[texture(1)]],
                             constant Depth_meters& parameters [[buffer(0)]],
                             const uint2 position [[thread_position_in_grid]]) {
    const float distance = distances.read(position).r;
    output.write(float4(float3(distance < background ? distance * parameters.meters : INFINITY), 1.0F), position);
}

[[kernel]] void
unit_normals(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> sums [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    const float3 sum = sums.read(position).rgb;
    const float3 magnitude = metal::abs(sum);
    const float scale = metal::max3(magnitude.x, magnitude.y, magnitude.z);
    const float3 normal = scale > 0.0F && metal::all(metal::isfinite(sum)) ? metal::precise::normalize(sum / scale) : float3(0.0F);
    output.write(float4(normal, 1.0F), position);
}
