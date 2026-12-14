#include <metal_stdlib>

#include "graphics/shading/color.h"
#include "graphics/shading/primitives.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void learned_tone_predict(metal::texture3d<float, metal::access::write> gain [[texture(0)]],
    metal::texture3d<float, metal::access::write> offset [[texture(1)]],
    metal::texture2d<float, metal::access::sample> thumbnail [[texture(2)]],
    const device float* const weights [[buffer(0)]],
    const uint2 cell [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 extent(gain.get_width(), gain.get_height());
    const float2 uv = (float2(cell) + 0.5F) / extent;
    const auto mean = [&](const auto... i) { return (... + thumbnail.sample(linear, uv + float2(i % 3 - 1, i / 3 - 1) * (0.5F / extent)).rgb) / float(sizeof...(i)); };
    const float3 image = mean(0, 1, 2, 3, 4, 5, 6, 7, 8);
    const auto unit = [&](const uint index) {
        const device float* const w = weights + 7U * index;
        return float2(metal::dot(image, float3(w[0], w[1], w[2])) + metal::dot(uv, float2(w[4], w[5])) + w[6], w[3]);
    };
    const auto units = [&](const uint first) { return metal::transpose(metal::float4x2(unit(first), unit(first + 1U), unit(first + 2U), unit(first + 3U))); };
    const metal::float2x4 near = units(0U);
    const metal::float2x4 far = units(4U);
    const auto predicted = [&](const uint layer) {
        const float lightness = (float(layer) + 0.5F) / float(gain.get_depth());
        const float4 first = metal::max(near[0] + lightness * near[1], 0.0F);
        const float4 second = metal::max(far[0] + lightness * far[1], 0.0F);
        const auto coefficient = [&](const uint lane) {
            const device float* const w = weights + 56U + 9U * lane;
            return metal::dot(first, float4(w[0], w[1], w[2], w[3])) + metal::dot(second, float4(w[4], w[5], w[6], w[7])) + w[8];
        };
        gain.write(float4(coefficient(0U), coefficient(1U), coefficient(2U), 0.0F), uint3(cell, layer));
        offset.write(float4(coefficient(3U), coefficient(4U), coefficient(5U), 0.0F), uint3(cell, layer));
    };
    const auto layers = [&](const auto& self, const uint layer) -> void {
        predicted(layer);
        layer + 1U < gain.get_depth() ? self(self, layer + 1U) : void();
    };
    layers(layers, 0U);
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
    const float3 graded = color.rgb * metal::exp2(metal::clamp(gain.sample(linear, at).rgb, -8.0F, 8.0F)) + offset.sample(linear, at).rgb;
    output.write(premultiply(float4(metal::mix(color.rgb, graded, strength), color.a)), id);
}
