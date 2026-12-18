#include <metal_stdlib>

// --- [CONSTANTS] -----------------------------------------------------------------------

constant int addend [[function_constant(0)]];
constant int stride [[function_constant(3)]];

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void compute_probe(
    const device int* source [[buffer(2)]], constant int& bias [[buffer(5)]], device int* output [[buffer(7)]], uint2 position [[thread_position_in_grid]], uint2 extent [[threads_per_grid]]) {
    output[position.y * extent.x + position.x] = (source[position.x] + bias) * int(position.y + 1U);
}

[[kernel]] void constant_probe(device int* output [[buffer(0)]], uint index [[thread_position_in_grid]]) {
    const int step = is_function_constant_defined(stride) ? stride : 1;
    output[index] = addend + step * int(index);
}

[[kernel]] void group_reversal(device int* values [[buffer(0)]],
    threadgroup int* staged [[threadgroup(0)]],
    uint lane [[thread_index_in_threadgroup]],
    uint lanes [[threads_per_threadgroup]],
    uint index [[thread_position_in_grid]]) {
    staged[lane] = values[index];
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    values[index] = staged[lanes - 1U - lane];
}

[[kernel]] void texture_probe(metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::write> output [[texture(0)]],
    constant float& scale [[buffer(0)]],
    uint2 position [[thread_position_in_grid]]) {
    const float4 texel = source.read(position);
    output.write(float4(texel.rgb * scale, texel.a + 0.25F), position);
}

[[vertex]] float4 covering_vertex(uint index [[vertex_id]]) { return float4(float2(uint2(index << 1U, index) & 2U) * 2.0F - 1.0F, 0.0F, 1.0F); }

[[fragment]] float4 solid_fragment(constant float4& color [[buffer(3)]]) { return color; }
