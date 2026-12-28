#include <metal_stdlib>

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[vertex]] float4 rhino_light_vertex(const uint corner [[vertex_id]]) { return float4(corner == 1U ? 3.0F : -1.0F, corner == 2U ? 3.0F : -1.0F, 0.0F, 1.0F); }

[[fragment]] float4 rhino_light_fragment(
    const float4 position [[position]], const float4 light [[color(0)]], device metal::atomic_float* sums [[buffer(0)]], constant uint& width [[buffer(1)]], constant float& share [[buffer(2)]]) {
    const uint2 pixel = uint2(position.xy);
    device metal::atomic_float* const sum = sums + 4U * (pixel.y * width + pixel.x);
    const auto add = [&](const uint channel) { metal::atomic_fetch_add_explicit(sum + channel, share * light[channel], metal::memory_order_relaxed); };
    add(0U);
    add(1U);
    add(2U);
    add(3U);
    return float4(0.0F);
}
