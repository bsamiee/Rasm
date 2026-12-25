#include "graphics/shading/grid.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint row_waves = 64U;
constexpr constant uint column_texels = 1U << 14U;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel, max_total_threads_per_threadgroup(row_waves)]] void image_row_prefix(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant uint& inclusive [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]],
    const uint group [[simdgroup_index_in_threadgroup]],
    const uint groups [[simdgroups_per_threadgroup]]) {
    threadgroup float4 totals[row_waves];
    const float4 value = input.read(position);
    const float4 within = inclusive != 0U ? metal::simd_prefix_inclusive_sum(value) : metal::simd_prefix_exclusive_sum(value);
    const auto across = [&] {
        const float4 total = metal::simd_sum(value);
        static_cast<void>(metal::simd_is_first() ? (totals[group] = total) : total);
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        const float4 prefix = fold(Steps<row_waves>(group), float4(0.0F), [&](const uint prior, const float4 sum) { return sum + totals[prior]; });
        return prefix + within;
    };
    output.write(groups > 1U ? across() : within, position);
}

[[kernel]] void image_sum_columns(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]]) {
    const uint2 position = grid_position();
    output.write(fold(Steps<column_texels>(input.get_height()), float4(0.0F), [&](const uint row, const float4 sum) { return sum + input.read(uint2(position.x, row)); }), position);
}
