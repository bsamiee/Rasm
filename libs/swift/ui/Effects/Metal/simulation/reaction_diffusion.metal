#include <metal_stdlib>

#include "coverage.h"
#include "graphics/effects/procedural.h"

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

template <int... D>
static inline auto stencil_sum(const metal::texture2d<float, metal::access::read> field, const int2 p, metal::integer_sequence<int, D...>) -> float2 {
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    return (... + field.read(edge, p, int2(D % 3 - 1, D / 3 - 1)).xy);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void field_reaction_diffusion_seed(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant shader_scatter& spots [[buffer(0)]], const uint2 gid [[thread_position_in_grid]]) {
    const float2 extent(output.get_width(), output.get_height());
    const float2 position = float2(gid) + 0.5F;
    const float pixel = 1.0F / metal::min(extent.x, extent.y);
    const Coverage_place at{float4(0.0F, 0.0F, extent), position, 1.0F, metal_display_encoding_linear_srgb, {}};
    const auto read = scatter_reader(spots, at, [](const float2) { return half4(0.0H, 0.0H, 0.0H, 1.0H); });
    const float amount = scatter_covered(spots.elements, 0.25F, (position - 0.5F * extent) * pixel, pixel, read);
    output.write(float4(1.0F - 0.5F * amount, 0.25F * amount, 0.0F, 1.0F), gid);
}

[[kernel]] void field_reaction_diffusion(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant shader_reaction_diffusion_uniforms& uniforms [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float2 center = input.read(gid).xy;
    const float2 laplacian =
        0.2F * stencil_sum(input, int2(gid), metal::integer_sequence<int, 3, 5, 1, 7>{}) + 0.05F * stencil_sum(input, int2(gid), metal::integer_sequence<int, 0, 2, 6, 8>{}) - center;
    const float2 extent(output.get_width(), output.get_height());
    const Coverage_place at{float4(0.0F, 0.0F, extent), float2(gid) + 0.5F, 1.0F, metal_display_encoding_linear_srgb, {}};
    const auto concentration = [&] { return float4(float3(center.y), 1.0F); };
    const auto [feed, kill] = metal::max(float2(varied(uniforms.feed_rate, at, concentration), varied(uniforms.kill_rate, at, concentration)), 0.0F);
    const float2 diffusion(uniforms.diffusion_a, uniforms.diffusion_b);
    const float uvv = center.x * center.y * center.y;
    const float2 rate = diffusion * laplacian + float2(-uvv, uvv) + float2(feed, -(feed + kill)) * float2(1.0F - center.x, center.y);
    output.write(float4(metal::saturate(center + rate * uniforms.delta_time), 0.0F, 1.0F), gid);
}

[[kernel]] void field_reaction_diffusion_display(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> field [[texture(1)]],
    constant float4& pigment [[buffer(0)]],
    constant float4& wash [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 extent(output.get_width(), output.get_height());
    const float2 concentration = field.sample(linear, (float2(gid) + 0.5F) / extent).xy;
    const float dye = metal::saturate(4.0F * concentration.y);
    const float base = metal::saturate(2.0F * (1.0F - concentration.x));
    output.write(metal::mix(wash * base, pigment, dye), gid);
}
