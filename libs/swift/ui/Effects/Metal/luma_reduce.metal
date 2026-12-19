#include <metal_stdlib>

#include "graphics/effects/coverage.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant uint luma_max_simdgroups = 32U;

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel, max_total_threads_per_threadgroup(256)]] void surface_luma_reduce(const metal::texture2d<float, metal::access::read> source [[texture(0)]],
    device shader_luma_reduce_result& result [[buffer(0)]],
    constant shader_luma_sampling& sampling [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint simd_idx [[simdgroup_index_in_threadgroup]],
    const uint simd_count [[simdgroups_per_threadgroup]],
    const uint simd_width [[threads_per_simdgroup]]) {
    threadgroup float2 partials[luma_max_simdgroups];
    const uint2 extent = uint2(source.get_width(), source.get_height());
    const auto read = [&](const uint2 at) {
        const float4 pixel = source.read(at);
        const float4 linear = display_decoded(float4(pixel.rgb, metal::saturate(pixel.a)), sampling.pixels);
        const float weighted = rec709_luma(linear.rgb);
        return linear.a > 0.0F && metal::isfinite(weighted) ? float2(metal::max(weighted, 0.0F), linear.a) : float2(0.0F);
    };
    const auto bounded = [&] {
        const float2 step = float2(extent) / float2(sampling.grid);
        const auto tap = [&](const uint corner) {
            const float2 phase = 0.25F + 0.5F * float2(corner & 1U, corner >> 1U);
            return read(metal::min(uint2((float2(gid) + phase) * step), extent - 1U));
        };
        const auto average = [&](const auto... corners) { return (... + tap(corners)) / float(sizeof...(corners)); };
        return average(0U, 1U, 2U, 3U);
    };
    const float2 moment = metal::all(sampling.grid == extent) ? read(gid) : bounded();

    const auto published = [&](const float2 total) {
        const auto publish = [&](device metal::atomic_float& sum, const float part) {
            return metal::simd_is_first() && part > 0.0F ? metal::atomic_fetch_add_explicit(&sum, part, metal::memory_order_relaxed) : 0.0F;
        };
        return float2(publish(result.sum_luma, total.x), publish(result.sum_weight, total.y));
    };
    const float2 subtotal = metal::simd_sum(moment);
    const auto across = [&] {
        static_cast<void>(metal::simd_is_first() ? (partials[simd_idx] = subtotal) : subtotal);
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        return simd_idx == 0U ? published(metal::simd_sum(lane < simd_count ? partials[lane] : float2(0.0F))) : float2(0.0F);
    };
    static_cast<void>(simd_count > 1U && simd_count <= metal::min(luma_max_simdgroups, simd_width) ? across() : published(subtotal));
}
