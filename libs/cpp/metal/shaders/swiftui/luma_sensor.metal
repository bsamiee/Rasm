#include <metal_stdlib>

#include "metal/shaders/shared/msl/color.h"
#include "metal/shaders/shared/msl/swiftui.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr constant uint luma_max_simdgroups = 32U;
constexpr constant float luma_fixed_scale = 64.0F;

} // namespace

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel, max_total_threads_per_threadgroup(256)]] void surface_luma_reduce(const metal::texture2d<half, metal::access::read> source [[texture(0)]],
                                                                            device Luma_reduce_result& result [[buffer(0)]],
                                                                            const uint2 gid [[thread_position_in_grid]],
                                                                            const uint lane [[thread_index_in_simdgroup]],
                                                                            const uint simd_idx [[simdgroup_index_in_threadgroup]],
                                                                            const uint simd_count [[simdgroups_per_threadgroup]]) {
    threadgroup float2 tg_partials[luma_max_simdgroups];

    const bool in_bounds = gid.x < source.get_width() && gid.y < source.get_height();
    const half4 px = in_bounds ? source.read(gid) : half4(0.0H);
    const float local_weight = in_bounds ? metal::saturate(float(px.a)) : 0.0F;
    const float3 straight = local_weight > 1e-4F ? float3(px.rgb) / local_weight : float3(0.0F);
    const float local_luma = metal::clamp(metal::dot(straight, color_rec709_luma), 0.0F, 4.0F) * local_weight;

    const float2 sg_sum = float2(metal::simd_sum(local_luma), metal::simd_sum(local_weight));
    if (lane == 0U) {
        tg_partials[simd_idx] = sg_sum;
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);

    if (simd_idx == 0U) {
        const float2 partial = lane < simd_count ? tg_partials[lane] : float2(0.0F);
        const float2 total = float2(metal::simd_sum(partial.x), metal::simd_sum(partial.y));
        if (lane == 0U) {
            const uint scaled_luma = uint(metal::round(total.x * luma_fixed_scale));
            const uint scaled_weight = uint(metal::round(total.y * luma_fixed_scale));
            if (scaled_luma > 0U) {
                metal::atomic_fetch_add_explicit(&result.sum_luma_fixed, scaled_luma, metal::memory_order_relaxed);
            }
            if (scaled_weight > 0U) {
                metal::atomic_fetch_add_explicit(&result.sum_weight_fixed, scaled_weight, metal::memory_order_relaxed);
            }
        }
    }
}
