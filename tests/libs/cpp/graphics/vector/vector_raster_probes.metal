#include "graphics/vector/vector.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void vector_composite_probe(const device rasm_vector_primitive* primitives [[buffer(0)]],
    const device float2* fields [[buffer(1)]],
    const device float4* backdrops [[buffer(2)]],
    device float4* output [[buffer(3)]],
    uint i [[thread_position_in_grid]]) {
    output[i] = float4(vector_composite(primitives[i], 1.0F, float2(0.5F))(half4(backdrops[i]), fields[i]));
}

[[kernel]] void bezier_distance_probe(
    constant metal::float3x2& curve [[buffer(0)]], const device float2* positions [[buffer(1)]], device float* distances [[buffer(2)]], uint i [[thread_position_in_grid]]) {
    distances[i] = sq_bezier_distance_sq(curve, positions[i]);
}
