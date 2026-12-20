#include "graphics/imaging/grid.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel, max_total_threads_per_threadgroup(64)]] void image_row_prefix(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant uint& inclusive [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]],
    const uint group [[simdgroup_index_in_threadgroup]],
    const uint groups [[simdgroups_per_threadgroup]]) {
    threadgroup float4 totals[64];
    const float4 value = input.read(position);
    const float4 within = inclusive != 0U ? metal::simd_prefix_inclusive_sum(value) : metal::simd_prefix_exclusive_sum(value);
    const auto across = [&] {
        const float4 total = metal::simd_sum(value);
        static_cast<void>(metal::simd_is_first() ? (totals[group] = total) : total);
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        const float4 prefix = fold(0U, group, 1U, float4(0.0F), [&](const uint prior, const float4 sum) { return sum + totals[prior]; });
        return prefix + within;
    };
    output.write(groups > 1U ? across() : within, position);
}

[[kernel]] void image_sum_columns(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]]) {
    const uint2 position = grid_position();
    output.write(fold(0U, input.get_height(), 1U, float4(0.0F), [&](const uint row, const float4 sum) { return sum + input.read(uint2(position.x, row)); }), position);
}

[[kernel]] void image_minimum(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> input [[texture(1)]], constant uint& quads [[buffer(0)]]) {
    const uint2 position = grid_position();
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const uint2 extent(input.get_width(), input.get_height());
    const uint count = metal::clamp(quads, 1U, (metal::max(extent.x, extent.y) + 1U) / 2U);
    const uint2 first = metal::min(2U * count * position, extent - 1U);
    const uint2 taps = metal::min(uint2(count), (extent - first + 1U) / 2U);
    const float minimum = fold_grid(taps, INFINITY, [&](const uint2 at, const float held) {
        const float4 quad = input.gather(edge, float2(first + 2U * at + 1U));
        const float2 pairs = metal::fmin(quad.xy, quad.zw);
        return metal::fmin(held, metal::fmin(pairs.x, pairs.y));
    });
    output.write(float4(minimum), position);
}
