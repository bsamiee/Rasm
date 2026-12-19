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
        return fold(0U, group, 1U, within, [&](const uint prior, const float4 sum) { return sum + totals[group - prior - 1U]; });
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
    const uint2 origin = 2U * quads * position + 1U;
    const auto reduce = [&](const auto& self, const float minimum, const uint2 tap) -> float {
        const float4 quad = input.gather(edge, float2(origin + 2U * tap));
        const float least = metal::fmin(minimum, metal::fmin(metal::fmin(quad.x, quad.y), metal::fmin(quad.z, quad.w)));
        const uint2 next = metal::select(tap + uint2(1U, 0U), uint2(0U, tap.y + 1U), bool2(tap.x + 1U >= quads));
        return next.y < quads ? self(self, least, next) : least;
    };
    output.write(float4(reduce(reduce, INFINITY, uint2(0U))), position);
}
