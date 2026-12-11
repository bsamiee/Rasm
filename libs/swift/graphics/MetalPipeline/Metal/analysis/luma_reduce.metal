#include <metal_stdlib>

#include "graphics/shading/color.h"
#include "luma.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr constant uint luma_max_simdgroups = 32U;

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel, max_total_threads_per_threadgroup(256)]] void surface_luma_reduce(const metal::texture2d<half, metal::access::read> source [[texture(0)]],
                                                                            device rasm_luma_reduce_result& result [[buffer(0)]],
                                                                            const uint2 gid [[thread_position_in_grid]],
                                                                            const uint lane [[thread_index_in_simdgroup]],
                                                                            const uint simd_idx [[simdgroup_index_in_threadgroup]],
                                                                            const uint simd_count [[simdgroups_per_threadgroup]]) {
    threadgroup float2 tg_partials[luma_max_simdgroups];

    const bool inside = metal::all(gid < uint2(source.get_width(), source.get_height()));
    const float4 px = inside ? float4(source.read(gid)) : float4(0.0F);
    const float weight = metal::saturate(px.a);
    const float luma = metal::clamp(rec709_luma(px.rgb), 0.0F, 4.0F * weight);

    const float2 sg_sum = metal::simd_sum(float2(luma, weight));
    if (lane == 0U) {
        tg_partials[simd_idx] = sg_sum;
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);

    if (simd_idx == 0U) {
        const float2 total = metal::simd_sum(lane < simd_count ? tg_partials[lane] : float2(0.0F));
        if (lane == 0U && total.x > 0.0F) {
            metal::atomic_fetch_add_explicit(&result.sum_luma, total.x, metal::memory_order_relaxed);
        }
        if (lane == 0U && total.y > 0.0F) {
            metal::atomic_fetch_add_explicit(&result.sum_weight, total.y, metal::memory_order_relaxed);
        }
    }
}
