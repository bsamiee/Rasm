#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>

#include <metal_stdlib>
#include <metal_tensor>

#include "graphics/shading/numerics/iteration.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint stated [[function_constant(0)]];
constant uint tenfold = metal::is_function_constant_defined(stated) ? 10U * stated : 1U;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void constant_followed(device uint* values [[buffer(0)]], const uint at [[thread_position_in_grid]]) { values[at] = tenfold; }

[[kernel, required_threads_per_threadgroup(64, 1, 1)]] void group_totals(const device uint* values [[buffer(0)]],
    device uint* totals [[buffer(1)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint group [[threadgroup_position_in_grid]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    threadgroup uint subtotals[2];
    const uint sum = metal::simd_sum(values[group * 64U + index]);
    metal::simd_is_first() ? void(subtotals[wave] = sum) : void();
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    index == 0U ? void(totals[group] = subtotals[0] + (waves > 1U ? subtotals[1] : 0U)) : void();
}

[[kernel, required_threads_per_threadgroup(4, 1, 1)]] void barrier_reached(const device uint& meeting [[buffer(0)]], const uint index [[thread_index_in_threadgroup]]) {
    index < meeting ? metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup) : void();
}

[[kernel]] void lanes_read(
    device uint* ranks [[buffer(0)]], device uint* next [[buffer(1)]], device uint* reached [[buffer(2)]], const uint at [[thread_position_in_grid]], const uint lane [[thread_index_in_simdgroup]]) {
    ranks[at] = metal::simd_prefix_exclusive_sum(lane % 3U == 0U ? 1U : 0U);
    next[at] = metal::simd_shuffle_down(10U * lane, ushort(1));
    lane % 2U == 0U ? void(reached[at] = metal::simd_sum(1U)) : void();
}

[[kernel]] void tallied(device metal::atomic_uint* bins [[buffer(0)]], device metal::atomic_float& sum [[buffer(1)]], const uint2 at [[thread_position_in_grid]]) {
    metal::atomic_fetch_add_explicit(&bins[at.x % 4U], 1U, metal::memory_order_relaxed);
    metal::atomic_fetch_add_explicit(&sum, 0.5F, metal::memory_order_relaxed);
}

[[kernel, required_threads_per_threadgroup(32, 1, 1)]] void multiplied(const device float* left [[buffer(0)]], const device float* right [[buffer(1)]], device float* product [[buffer(2)]]) {
    constexpr auto shape = mpp::tensor_ops::matmul2d_descriptor(32, 4, 8, false, false);
    const mpp::tensor_ops::matmul2d<shape, mpp::tensor_ops::execution_simdgroup> multiply;
    auto rows = metal::tensor<const device float, metal::extents<int, 8, 32>, metal::tensor_inline>(left, metal::extents<int, 8, 32>());
    auto columns = metal::tensor<const device float, metal::extents<int, 4, 8>, metal::tensor_inline>(right, metal::extents<int, 4, 8>());
    auto held = multiply.get_destination_cooperative_tensor<decltype(rows), decltype(columns), float>();
    multiply.run(rows, columns, held);
    each(Steps<128U>(uint(held.get_capacity())), [&](const uint at) { held.set(ushort(at), held.get(ushort(at)) + 1.0F); });
    held.store(metal::tensor<device float, metal::extents<int, 4, 32>, metal::tensor_inline>(product, metal::extents<int, 4, 32>()));
}

[[kernel]] void filtered(metal::texture2d<float, metal::access::write> out [[texture(0)]], metal::texture2d<float> picture [[texture(1)]], const uint2 at [[thread_position_in_grid]]) {
    constexpr metal::sampler smooth(metal::filter::linear, metal::address::repeat);
    out.write(picture.sample(smooth, (float2(at) + 0.75F) / float2(out.get_width(), out.get_height())), at);
}
