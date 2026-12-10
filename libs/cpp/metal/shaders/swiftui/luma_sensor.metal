#include <metal_stdlib>

#include "metal/shaders/shared/msl/color.h"
#include "metal/shaders/shared/msl/swiftui.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr constant uint luma_tg_threads = 256U;
constexpr constant float luma_fixed_scale = 64.0F;

} // namespace

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void surface_luma_reduce(const metal::texture2d<half, metal::access::read> source [[texture(0)]],
                                    device Luma_reduce_result& result [[buffer(0)]],
                                    const uint2 gid [[thread_position_in_grid]],
                                    const uint tid [[thread_index_in_threadgroup]]) {
    threadgroup float tg_luma[luma_tg_threads];
    threadgroup float tg_weight[luma_tg_threads];

    const bool in_bounds = gid.x < source.get_width() && gid.y < source.get_height();
    float local_luma = 0.0F;
    float local_weight = 0.0F;
    if (in_bounds) {
        const half4 px = source.read(gid);
        const float w = metal::saturate(float(px.a));
        const float3 straight = w > 1e-4F ? float3(px.rgb) / w : float3(0.0F);
        local_luma = metal::clamp(metal::dot(straight, color_rec709_luma), 0.0F, 4.0F) * w;
        local_weight = w;
    }

    tg_luma[tid] = local_luma;
    tg_weight[tid] = local_weight;
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);

    for (uint stride = luma_tg_threads / 2U; stride > 0U; stride >>= 1U) {
        if (tid < stride) {
            tg_luma[tid] += tg_luma[tid + stride];
            tg_weight[tid] += tg_weight[tid + stride];
        }
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    }

    if (tid == 0U) {
        const uint scaled_luma = uint(metal::round(tg_luma[0] * luma_fixed_scale));
        const uint scaled_weight = uint(metal::round(tg_weight[0] * luma_fixed_scale));
        if (scaled_luma > 0U) {
            metal::atomic_fetch_add_explicit(&result.sum_luma_fixed, scaled_luma, metal::memory_order_relaxed);
        }
        if (scaled_weight > 0U) {
            metal::atomic_fetch_add_explicit(&result.sum_weight_fixed, scaled_weight, metal::memory_order_relaxed);
        }
    }
}
