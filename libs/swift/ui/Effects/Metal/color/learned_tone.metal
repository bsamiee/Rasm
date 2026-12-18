#include <metal_stdlib>

#include "graphics/shading/color.h"
#include "graphics/shading/primitives.h"

#pragma METAL fp math_mode(relaxed)

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void learned_tone_predict(metal::texture3d<float, metal::access::write> gain [[texture(0)]],
    metal::texture3d<float, metal::access::write> offset [[texture(1)]],
    metal::texture2d<float, metal::access::sample> thumbnail [[texture(2)]],
    const device float* const weights [[buffer(0)]],
    const uint3 cell [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float3 extent(gain.get_width(), gain.get_height(), gain.get_depth());
    const float3 at = (float3(cell) + 0.5F) / extent;
    const auto mean = [&](const auto... i) { return (... + thumbnail.sample(linear, at.xy + float2(i % 3 - 1, i / 3 - 1) * (0.5F / extent.xy)).rgb) / float(sizeof...(i)); };
    const float3 image = mean(0, 1, 2, 3, 4, 5, 6, 7, 8);
    const auto activation = [&](const uint unit) {
        const device float* const w = weights + 7U * unit;
        return metal::max(0.0F, metal::dot(image, float3(w[0], w[1], w[2])) + metal::dot(at.zxy, float3(w[3], w[4], w[5])) + w[6]);
    };
    const float4 first(activation(0U), activation(1U), activation(2U), activation(3U));
    const float4 second(activation(4U), activation(5U), activation(6U), activation(7U));
    const auto coefficient = [&](const uint lane) {
        const device float* const w = weights + 56U + 9U * lane;
        return metal::dot(first, float4(w[0], w[1], w[2], w[3])) + metal::dot(second, float4(w[4], w[5], w[6], w[7])) + w[8];
    };
    gain.write(float4(coefficient(0U), coefficient(1U), coefficient(2U), 0.0F), cell);
    offset.write(float4(coefficient(3U), coefficient(4U), coefficient(5U), 0.0F), cell);
}

[[kernel]] void learned_tone(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture3d<float, metal::access::sample> gain [[texture(2)]],
    metal::texture3d<float, metal::access::sample> offset [[texture(3)]],
    constant float& strength [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float4 color = unpremultiply(source.read(id));
    const float3 at((float2(id) + 0.5F) / float2(output.get_width(), output.get_height()), metal::saturate(rec709_luma(color.rgb)));
    const float3 graded = color.rgb * metal::fast::exp2(metal::clamp(gain.sample(linear, at).rgb, -8.0F, 8.0F)) + offset.sample(linear, at).rgb;
    output.write(premultiply(float4(metal::mix(color.rgb, graded, strength), color.a)), id);
}
