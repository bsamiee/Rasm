#include <metal_stdlib>

#include "graphics/shading/numerics/iteration.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[vertex]] auto rhino_light_vertex(const uint corner [[vertex_id]]) -> float4 { return float4(float2(uint2(corner << 1U, corner) & 2U) * 2.0F - 1.0F, 0.0F, 1.0F); }

[[fragment]] auto rhino_light_fragment(const float4 position [[position]], const float4 light [[color(0)]], device metal::atomic_float* const sums [[buffer(0)]], constant uint& width [[buffer(1)]])
    -> float4 {
    const uint2 pixel = uint2(position.xy);
    const float4 scaled = light * (1.0F / float(metal::get_num_samples()));
    device metal::atomic_float* const sum = sums + 4U * (pixel.y * width + pixel.x);
    each(Steps<4U>(), [&](const uint channel) { metal::atomic_fetch_add_explicit(sum + channel, scaled[channel], metal::memory_order_relaxed); });
    return float4(0.0F);
}
