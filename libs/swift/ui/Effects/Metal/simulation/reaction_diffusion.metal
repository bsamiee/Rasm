#include <metal_stdlib>

#include "graphics/effects/effects.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <int... D>
static inline auto stencil_sum(const metal::texture2d<float, metal::access::read> field, const int2 p, metal::integer_sequence<int, D...>) -> float2 {
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    return (... + field.read(edge, p, int2(D % 3 - 1, D / 3 - 1)).xy);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void field_reaction_diffusion_seed(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    constant uint& seed [[buffer(0)]],
    constant float& scale [[buffer(1)]],
    const device uint& initialized [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) {
#pragma METAL fp math_mode(relaxed)
    if (initialized == 0U) {
        const float extent = float(metal::min(output.get_width(), output.get_height()));
        const float cell_size = extent / metal::clamp(scale, 1.0F, metal::max(extent * 0.25F, 1.0F));
        const float2 cell_position = (float2(gid) + 0.5F) / cell_size;
        const uint2 cell = uint2(metal::floor(cell_position));
        const float3 draws = unit_draws(pcg(uint3(cell, seed)));
        const float2 center = 0.3F + 0.4F * draws.xy;
        const float radius = metal::max(0.12F + 0.12F * draws.z, 0.75F / cell_size);
        const float amount = 1.0F - metal::smoothstep(radius * 0.75F, radius, metal::length(metal::fract(cell_position) - center));
        output.write(float4(1.0F - 0.5F * amount, 0.25F * amount, 0.0F, 1.0F), gid);
    }
}

[[kernel]] void field_reaction_diffusion(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant shader_reaction_diffusion_uniforms& uniforms [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float2 center = input.read(gid).xy;
    const float2 laplacian =
        0.2F * stencil_sum(input, int2(gid), metal::integer_sequence<int, 3, 5, 1, 7>{}) + 0.05F * stencil_sum(input, int2(gid), metal::integer_sequence<int, 0, 2, 6, 8>{}) - center;
    const float2 diffusion = metal::max(float2(uniforms.diffusion_a, uniforms.diffusion_b), 0.0F);
    const auto [feed, kill] = metal::max(float2(uniforms.feed_rate, uniforms.kill_rate), 0.0F);
    const float dt = metal::clamp(uniforms.delta_time, 0.0F, 1.0F / metal::max(1.0F, metal::max(diffusion.x, diffusion.y) + feed + kill));
    const float uvv = center.x * center.y * center.y;
    const float2 rate = diffusion * laplacian + float2(-uvv, uvv) + float2(feed, -(feed + kill)) * float2(1.0F - center.x, center.y);
    output.write(float4(metal::saturate(center + rate * dt), 0.0F, 1.0F), gid);
}
