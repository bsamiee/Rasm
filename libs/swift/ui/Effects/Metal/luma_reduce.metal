#include <metal_stdlib>

#include "graphics/effects/coverage.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint luma_threads = 256U;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel, max_total_threads_per_threadgroup(luma_threads)]] void surface_luma_reduce(const metal::texture2d<float, metal::access::read> source [[texture(0)]],
    device shader_luma_reduce_result& result [[buffer(0)]],
    constant shader_luma_sampling& sampling [[buffer(1)]],
    const uint2 position [[thread_position_in_grid]],
    const uint index [[thread_index_in_threadgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    threadgroup float2 subtotals[luma_threads / least_lanes];
    threadgroup float2 total;
    const uint2 extent = texture_extent(source);
    const auto read = [&](const uint2 at) {
        const float4 pixel = source.read(at);
        const float4 linear = display_decoded(float4(pixel.rgb, metal::saturate(pixel.a)), sampling.pixels);
        const float weighted = rec709_luma(linear.rgb);
        return linear.a > 0.0F && metal::isfinite(weighted) ? float2(metal::max(weighted, 0.0F), linear.a) : float2(0.0F);
    };
    const auto spread = [&] {
        const float2 step = float2(extent) / float2(sampling.grid);
        return fold(Steps<4U>(), float2(0.0F), [&](const uint corner, const float2 held) {
            const float2 phase = 0.25F + 0.5F * float2(corner & 1U, corner >> 1U);
            return held + 0.25F * read(metal::min(uint2((float2(position) + phase) * step), extent - 1U));
        });
    };
    const float2 sum = group_reduced(
        metal::all(sampling.grid == extent) ? read(position) : spread(),
        float2(0.0F),
        subtotals,
        total,
        {wave, waves},
        [](const float2 value) { return metal::simd_sum(value); },
        metal::plus<float2>{});
    const auto publish = [&](device metal::atomic_float& held, const float part) { return metal::atomic_fetch_add_explicit(&held, part, metal::memory_order_relaxed); };
    each(Steps<1U>(uint(index == 0U && sum.y > 0.0F)), [&](const uint) { return float2(publish(result.sum_luma, sum.x), publish(result.sum_weight, sum.y)); });
}
