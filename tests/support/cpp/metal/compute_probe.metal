#include <metal_stdlib>

// --- [CONSTANTS] -----------------------------------------------------------------------

constant int addend [[function_constant(0)]];
constant int stride [[function_constant(3)]];
constant bool shifts_enabled [[function_constant(4)]];
constexpr constant uint group_capacity = 32U;

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void compute_probe(
    const device int* source [[buffer(2)]], constant int& bias [[buffer(5)]], device int* output [[buffer(7)]], uint2 position [[thread_position_in_grid]], uint2 extent [[threads_per_grid]]) {
    output[position.y * extent.x + position.x] = (source[position.x] + bias) * int(position.y + 1U);
}

[[kernel]] void constant_probe(device int* output [[buffer(0)]], const device int* shifts [[buffer(5), function_constant(shifts_enabled)]], uint index [[thread_position_in_grid]]) {
    const int step = is_function_constant_defined(stride) ? stride : 1;
    const int shift = shifts_enabled ? shifts[index] : 0;
    output[index] = addend + step * int(index) + shift;
}

[[kernel, max_total_threads_per_threadgroup(group_capacity)]] void group_permutation(const device int* source [[buffer(0)]],
    device int4* output [[buffer(7)]],
    threadgroup int* reversed [[threadgroup(0)]],
    threadgroup int2* rotated [[threadgroup(3)]],
    uint lane [[thread_index_in_threadgroup]],
    uint lanes [[threads_per_threadgroup]],
    uint index [[thread_position_in_grid]]) {
    threadgroup uint tagged[group_capacity];
    const int value = source[index];
    tagged[lane] = as_type<uint>(value) ^ index;
    reversed[lane] = value;
    rotated[lane] = int2(-value, int(index));
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const int2 next = rotated[(lane + 1U) % lanes];
    output[index] = int4(reversed[lanes - 1U - lane], next, as_type<int>(tagged[0]));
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
