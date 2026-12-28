#include <metal_stdlib>

#include "graphics/effects/effect.h"
#include "graphics/effects/procedural.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void field_reaction_diffusion_seed(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<half> picture [[texture(1)]],
    constant shader_scatter& spots [[buffer(0)]],
    constant shading_color_encoding& encoding [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 extent = float2(texture_extent(output));
    const float2 position = shading::sample_position(gid);
    const float pixel = 1.0F / metal::min(extent.x, extent.y);
    const Site at{float4(0.0F, 0.0F, extent), position, 1.0F, encoding, {}};
    const auto read = scatter_reader(spots, at, [&](const float2 place) { return metal::is_null_texture(picture) ? half4(0.0H, 0.0H, 0.0H, 1.0H) : picture.sample(linear, place / extent); });
    const float amount = scatter_covered(spots.elements, 0.25F, (position - 0.5F * extent) * pixel, pixel, read);
    output.write(float4(1.0F - 0.5F * amount, 0.25F * amount, 0.0F, 1.0F), gid);
}

[[kernel]] void field_reaction_diffusion(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant shader_reaction_diffusion_uniforms& uniforms [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float4 stored = input.read(gid);
    const float2 center = stored.xy;
    const auto integrated = [&] {
        const float2 extent = float2(texture_extent(output));
        const Site at{float4(0.0F, 0.0F, extent), shading::sample_position(gid), 1.0F, shading_color_encoding{}, {}};
        const auto concentration = [&] { return float4(float3(center.y), 1.0F); };
        const auto [feed, kill] = metal::max(float2(varied(uniforms.feed_rate, at, concentration), varied(uniforms.kill_rate, at, concentration)), 0.0F);
        const float2 diffusion(uniforms.diffusion_a, uniforms.diffusion_b);
        const float reaction = center.y * center.y;
        const float2 loss = diffusion + float2(feed + reaction, feed + kill);
        const float step = metal::min(uniforms.delta_time, 1.0F / metal::max(1.0F, metal::max(loss.x, loss.y)));
        const float exchanged = center.x * reaction;
        const auto window = clamped_window(input, int2(gid), stored);
        const auto change = [&](const uint index) { return window[index].xy - center; };
        const float2 axial = change(3U) + change(5U) + change(1U) + change(7U);
        const float2 corners = change(0U) + change(2U) + change(6U) + change(8U);
        const float2 laplacian = metal::fma(axial, 4.0F, corners) * 0.05F;
        const float2 rate = diffusion * laplacian + float2(-exchanged, exchanged) + float2(feed, -(feed + kill)) * float2(1.0F - center.x, center.y);
        return metal::fma(rate, step, center);
    };
    output.write(float4(metal::saturate(uniforms.delta_time > 0.0F ? integrated() : center), 0.0F, 1.0F), gid);
}

[[kernel]] void field_reaction_diffusion_display(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> before [[texture(1)]],
    metal::texture2d<float, metal::access::sample> after [[texture(2)]],
    constant float4& pigment [[buffer(0)]],
    constant float4& wash [[buffer(1)]],
    constant float& share [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 place = shading::sample_position(gid) / float2(texture_extent(output));
    const float2 concentration = metal::mix(before.sample(linear, place).xy, after.sample(linear, place).xy, share);
    const float dye = metal::saturate(4.0F * concentration.y);
    const float base = metal::saturate(2.0F * (1.0F - concentration.x));
    output.write(metal::mix(wash * base, pigment, dye), gid);
}
