#include <metal_stdlib>

#include "graphics/effects/luma.h"
#include "graphics/shading/color.h"
#include "graphics/shading/primitives.h"

#pragma METAL fp math_mode(relaxed)

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant uint luma_max_simdgroups = 32U;

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel, max_total_threads_per_threadgroup(256)]] void surface_luma_reduce(const metal::texture2d<float, metal::access::read> source [[texture(0)]],
    device shader_luma_reduce_result& result [[buffer(0)]],
    constant shader_luma_sampling& sampling [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint simd_idx [[simdgroup_index_in_threadgroup]],
    const uint simd_count [[simdgroups_per_threadgroup]]) {
    threadgroup float2 partials[luma_max_simdgroups];
    const uint2 extent = uint2(source.get_width(), source.get_height());
    const auto read = [&](const uint2 at) {
        const float4 pixel = source.read(at);
        const float weight = sampling.pixels.alpha == shader_transition_alpha_opaque ? 1.0F : metal::saturate(pixel.a);
        const auto weighted_luma = [&] {
            const float3 straight = sampling.pixels.alpha == shader_transition_alpha_premultiplied ? safe_div(pixel.rgb, float3(weight)) : pixel.rgb;
            const float luma = rec709_luma(display_decoded(straight, sampling.pixels.encoding));
            return metal::isfinite(luma) ? float2(metal::max(luma, 0.0F) * weight, weight) : float2(0.0F);
        };
        return weight > 0.0F ? weighted_luma() : float2(0.0F);
    };
    const auto bounded = [&]() {
        const float2 step = float2(extent) / float2(sampling.grid);
        const auto tap = [&](const float2 phase) { return read(metal::min(uint2((float2(gid) + phase) * step), extent - 1U)); };
        return 0.25F * (tap(float2(0.25F, 0.25F)) + tap(float2(0.75F, 0.25F)) + tap(float2(0.25F, 0.75F)) + tap(float2(0.75F, 0.75F)));
    };
    const float2 moment = metal::all(sampling.grid == extent) ? read(gid) : bounded();

    const float2 partial = metal::simd_sum(moment);
    static_cast<void>(lane == 0U ? (partials[simd_idx] = partial) : partial);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);

    const float2 total = metal::simd_sum(lane < simd_count ? partials[lane] : float2(0.0F));
    const bool publishing = simd_idx == 0U && lane == 0U;
    const auto publish = [&](device metal::atomic_float& sum, const float part) {
        return publishing && part > 0.0F ? metal::atomic_fetch_add_explicit(&sum, part, metal::memory_order_relaxed) : 0.0F;
    };
    static_cast<void>(float2(publish(result.sum_luma, total.x), publish(result.sum_weight, total.y)));
}
