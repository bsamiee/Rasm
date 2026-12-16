#include <metal_stdlib>

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void compute_probe(
    const device int* source [[buffer(2)]], constant int& bias [[buffer(5)]], device int* output [[buffer(7)]], uint2 position [[thread_position_in_grid]], uint2 extent [[threads_per_grid]]) {
    output[position.y * extent.x + position.x] = (source[position.x] + bias) * int(position.y + 1U);
}

[[kernel]] void texture_probe(metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::write> output [[texture(0)]],
    constant float& scale [[buffer(0)]],
    uint2 position [[thread_position_in_grid]]) {
    const float4 texel = source.read(position);
    output.write(float4(texel.rgb * scale, texel.a + 0.25F), position);
}

[[vertex]] float4 point_vertex(uint index [[vertex_id]]) {
    return float4(float(index), 0.0F, 0.0F, 1.0F);
}

[[fragment]] float4 solid_fragment(constant float4& color [[buffer(3)]]) {
    return color;
}
