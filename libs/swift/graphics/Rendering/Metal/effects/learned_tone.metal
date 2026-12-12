#include <metal_stdlib>

#include "graphics/shading/color.h"
#include "graphics/shading/primitives.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void learned_tone_predict(metal::texture2d<float, metal::access::write> gain [[texture(0)]],
    metal::texture2d<float, metal::access::write> offset [[texture(1)]],
    metal::texture2d<float, metal::access::sample> thumbnail [[texture(2)]],
    constant uint2& tile [[buffer(0)]],
    const device float* const weights [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 cell(gid.x, gid.y % tile.y);
    const float2 extent(tile.x, tile.y);
    const float2 uv = (float2(cell) + 0.5F) / extent;
    const float lightness = (float(gid.y / tile.y) + 0.5F) * float(tile.y) / float(gain.get_height());
    const auto mean = [&](const auto... i) { return (... + thumbnail.sample(linear, uv + float2(i % 3 - 1, i / 3 - 1) * (0.5F / extent)).rgb) / float(sizeof...(i)); };
    const float3 image = mean(0, 1, 2, 3, 4, 5, 6, 7, 8);
    const auto activation = [&](const uint unit) {
        const device float* const w = weights + (7U * unit);
        const float signal = metal::dot(image, float3(w[0], w[1], w[2])) + metal::dot(float3(lightness, uv), float3(w[3], w[4], w[5])) + w[6];
        return metal::max(0.0F, signal);
    };
    const float4 first(activation(0U), activation(1U), activation(2U), activation(3U));
    const float4 second(activation(4U), activation(5U), activation(6U), activation(7U));
    const auto coefficient = [&](const uint lane) {
        const device float* const w = weights + 56U + (9U * lane);
        return metal::dot(first, float4(w[0], w[1], w[2], w[3])) + metal::dot(second, float4(w[4], w[5], w[6], w[7])) + w[8];
    };
    gain.write(float4(coefficient(0U), coefficient(1U), coefficient(2U), 0.0F), gid);
    offset.write(float4(coefficient(3U), coefficient(4U), coefficient(5U), 0.0F), gid);
}

[[kernel]] void learned_tone(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::sample> gain [[texture(2)]],
    metal::texture2d<float, metal::access::sample> offset [[texture(3)]],
    constant uint2& tile [[buffer(0)]],
    constant float& strength [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const float4 original = source.read(gid);
    const float4 color = unpremultiply(original);
    const float2 uv = (float2(gid) + 0.5F) / float2(output.get_width(), output.get_height());
    const float layers = float(gain.get_height() / tile.y);
    const float luma = metal::clamp(metal::saturate(rec709_luma(color.rgb)) * layers - 0.5F, 0.0F, layers - 1.0F);
    const float2 p = metal::clamp(uv * float2(tile), 0.5F, float2(tile) - 0.5F);
    const float2 floor_at = p + float2(0.0F, metal::floor(luma) * float(tile.y));
    const float2 ceil_at = p + float2(0.0F, metal::ceil(luma) * float(tile.y));
    const float blend = metal::fract(luma);
    const float3 multiplier = metal::exp2(metal::clamp(metal::mix(gain.sample(linear, floor_at).rgb, gain.sample(linear, ceil_at).rgb, blend), -8.0F, 8.0F));
    const float3 bias = metal::mix(offset.sample(linear, floor_at).rgb, offset.sample(linear, ceil_at).rgb, blend);
    const float3 graded = color.rgb * multiplier + bias;
    output.write(premultiply(float4(metal::mix(color.rgb, graded, strength), color.a)), gid);
}
