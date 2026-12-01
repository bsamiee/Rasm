#include <metal_stdlib>

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constant float background = 1e10f;

}

// --- [MODELS] --------------------------------------------------------------------------

struct depth_meters_terms {
    float meters;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void depth_meters(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                             metal::texture2d<float, metal::access::read> distances [[texture(1)]],
                             constant depth_meters_terms& terms [[buffer(0)]],
                             const uint2 position [[thread_position_in_grid]]) {
    const float distance = distances.read(position).r;
    output.write(float4(float3(distance < background ? distance * terms.meters : INFINITY), 1.0f), position);
}

[[kernel]] void
unit_normals(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> sums [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    const float3 sum = sums.read(position).rgb;
    const float length = metal::length(sum);
    output.write(float4(length > 0.0f ? sum / length : float3(0.0f), 1.0f), position);
}
