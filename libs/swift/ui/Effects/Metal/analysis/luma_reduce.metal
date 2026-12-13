#include <metal_stdlib>

#include "graphics/effects/luma.h"
#include "graphics/shading/color.h"
#include "graphics/shading/primitives.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr constant uint luma_max_simdgroups = 32U;

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel, max_total_threads_per_threadgroup(256)]] void surface_luma_reduce(const metal::texture2d<float, metal::access::read> source [[texture(0)]],
    device shader_luma_reduce_result& result [[buffer(0)]],
    constant uint4& controls [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint simd_idx [[simdgroup_index_in_threadgroup]],
    const uint simd_count [[simdgroups_per_threadgroup]]) {
    threadgroup float2 tg_partials[luma_max_simdgroups];

    const uint2 extent = uint2(source.get_width(), source.get_height());
    const auto read = [&](const uint2 at) {
        const float4 pixel = source.read(at);
        const float weight = controls.w == 2U ? 1.0F : metal::saturate(pixel.a);
        const auto weighted_luma = [&] {
            const float3 straight = controls.w == 0U ? safe_div(pixel.rgb, float3(weight)) : pixel.rgb;
            const float luma = rec709_luma(display_decoded(straight, controls.z));
            return metal::isfinite(luma) ? float2(metal::max(luma, 0.0F) * weight, weight) : float2(0.0F);
        };
        return weight > 0.0F ? weighted_luma() : float2(0.0F);
    };
    const auto bounded = [&]() {
        const float2 step = float2(extent) / float2(controls.xy);
        const auto tap = [&](const float2 phase) { return read(metal::min(uint2((float2(gid) + phase) * step), extent - 1U)); };
        return 0.25F * (tap(float2(0.25F, 0.25F)) + tap(float2(0.75F, 0.25F)) + tap(float2(0.25F, 0.75F)) + tap(float2(0.75F, 0.75F)));
    };
    const float2 moment = metal::all(controls.xy == extent) ? read(gid) : bounded();

    const float2 sg_sum = metal::simd_sum(moment);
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
