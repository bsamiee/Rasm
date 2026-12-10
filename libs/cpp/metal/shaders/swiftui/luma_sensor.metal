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

    const float4 px = float4(source.read(gid));
    const float weight = metal::saturate(px.a);
    const float luma = metal::select(0.0F, metal::clamp(metal::dot(px.rgb, color_rec709_luma), 0.0F, 4.0F * weight), weight > 1e-4F);

    const float2 sg_sum = metal::simd_sum(float2(luma, weight));
    if (lane == 0U) {
        tg_partials[simd_idx] = sg_sum;
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);

    if (simd_idx == 0U) {
        const uint2 scaled = uint2(metal::round(metal::simd_sum(lane < simd_count ? tg_partials[lane] : float2(0.0F)) * luma_fixed_scale));
        if (lane == 0U && scaled.x > 0U) {
            metal::atomic_fetch_add_explicit(&result.sum_luma_fixed, scaled.x, metal::memory_order_relaxed);
        }
        if (lane == 0U && scaled.y > 0U) {
            metal::atomic_fetch_add_explicit(&result.sum_weight_fixed, scaled.y, metal::memory_order_relaxed);
        }
    }
}
