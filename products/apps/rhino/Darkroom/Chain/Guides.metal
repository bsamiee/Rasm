#include <metal_stdlib>

#include "Guides.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constant float background = 1e10F;

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void depth_meters(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                             metal::texture2d<float, metal::access::read> distances [[texture(1)]],
                             constant DepthMeters& parameters [[buffer(0)]],
                             const uint2 position [[thread_position_in_grid]]) {
    const float distance = distances.read(position).r;
    output.write(float4(float3(distance < background ? distance * parameters.Meters : INFINITY), 1.0F), position);
}

[[kernel]] void
unit_normals(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> sums [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    const float3 sum = sums.read(position).rgb;
    const float length = metal::length(sum);
    output.write(float4(length > 0.0F ? sum / length : float3(0.0F), 1.0F), position);
}
