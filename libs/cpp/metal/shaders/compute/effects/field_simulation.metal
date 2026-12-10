#include <metal_stdlib>

#include "compute_shader_types.h"
#include "metal/shaders/shared/msl/optics.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);

}

// --- [OPERATIONS] ----------------------------------------------------------------------

template <int... D>
inline auto stencil_sum(const metal::texture2d<float, metal::access::read> field, const int2 p, metal::integer_sequence<int, D...>) -> float2 {
    return (... + field.read(edge, p, int2(D % 3 - 1, D / 3 - 1)).xy);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void field_reaction_diffusion(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                         metal::texture2d<float, metal::access::read> input [[texture(1)]],
                                         constant rasm_reaction_diffusion_uniforms& uniforms [[buffer(0)]],
                                         const uint2 gid [[thread_position_in_grid]]) {
    const float2 center = input.read(gid).xy;
    const float2 laplacian =
        0.2F * stencil_sum(input, int2(gid), metal::integer_sequence<int, 3, 5, 1, 7>{}) + 0.05F * stencil_sum(input, int2(gid), metal::integer_sequence<int, 0, 2, 6, 8>{}) - center;
    const auto [feed, kill, dt] = metal::clamp(float3(uniforms.feed_rate, uniforms.kill_rate, uniforms.delta_time), float3(0.01F, 0.03F, 0.1F), float3(0.1F, 0.08F, 1.0F));
    const float uvv = center.x * center.y * center.y;
    const float2 rate = float2(uniforms.diffusion_a, uniforms.diffusion_b) * laplacian + float2(-uvv, uvv) + float2(feed, -(feed + kill)) * float2(1.0F - center.x, center.y);
    output.write(float4(metal::saturate(center + rate * dt), 0.0F, 1.0F), gid);
}

[[kernel]] void field_procedural_plasma(metal::texture2d<half, metal::access::write> output [[texture(0)]],
                                        constant rasm_plasma_uniforms& uniforms [[buffer(0)]],
                                        const uint2 gid [[thread_position_in_grid]],
                                        const uint2 grid [[threads_per_grid]]) {
    const float2 t = (float2(gid) + 0.5F) * (metal::max(uniforms.frequency, 1.0F) / float2(grid));
    const float3 angle = uniforms.time * uniforms.speed * float3(1.0F, -0.7F, 1.3F) + float3(0.0F, M_PI_2_F, 0.0F) + float3(t, 0.8F * (t.x + t.y));
    const float3 color = foil_interference(metal::dot(metal::fast::sin(angle), float3(0.18F)), uniforms.intensity * 0.1F);
    output.write(half4(half3(color), 1.0H), gid);
}
