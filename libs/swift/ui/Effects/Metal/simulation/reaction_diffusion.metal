#include <metal_stdlib>

#include "coverage.h"
#include "graphics/effects/procedural.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto laplacian_at(const metal::texture2d<float, metal::access::read> field, const int2 at, const float2 center) -> float2 {
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const auto [northwest, north] = field.block_read<2, 1>(edge, at, int2(-1, -1));
    const auto [southwest, south] = field.block_read<2, 1>(edge, at, int2(-1, 1));
    const float2 west = field.read(edge, at, int2(-1, 0)).xy;
    const auto right = [&](const int row) { return field.read(edge, at + int2(1, row)).xy - center; };
    const float2 axial = (west - center) + right(0) + (north.xy - center) + (south.xy - center);
    const float2 corners = (northwest.xy - center) + right(-1) + (southwest.xy - center) + right(1);
    return metal::fma(axial, 4.0F, corners) * 0.05F;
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
    const auto integrated = [&] {
        const float2 extent(output.get_width(), output.get_height());
        const Coverage_place at{float4(0.0F, 0.0F, extent), float2(gid) + 0.5F, 1.0F, metal_display_encoding_linear_srgb, {}};
        const auto concentration = [&] { return float4(float3(center.y), 1.0F); };
        const auto [feed, kill] = metal::max(float2(varied(uniforms.feed_rate, at, concentration), varied(uniforms.kill_rate, at, concentration)), 0.0F);
        const float2 diffusion(uniforms.diffusion_a, uniforms.diffusion_b);
        const float reaction = center.y * center.y;
        const float2 loss = diffusion + float2(feed + reaction, feed + kill);
        const float step = metal::min(uniforms.delta_time, 1.0F / metal::max(1.0F, metal::max(loss.x, loss.y)));
        const float exchanged = center.x * reaction;
        const float2 rate = diffusion * laplacian_at(input, int2(gid), center) + float2(-exchanged, exchanged) + float2(feed, -(feed + kill)) * float2(1.0F - center.x, center.y);
        return metal::fma(rate, step, center);
    };
    output.write(float4(metal::saturate(uniforms.delta_time > 0.0F ? integrated() : center), 0.0F, 1.0F), gid);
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
