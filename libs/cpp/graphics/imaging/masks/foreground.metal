#include "foreground.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_foreground_estimate(metal::texture2d<float, metal::access::write> foreground [[texture(0)]],
    metal::texture2d<float, metal::access::write> background [[texture(1)]],
    metal::texture2d<float, metal::access::sample> source [[texture(2)]],
    metal::texture2d<float, metal::access::sample> matte [[texture(3)]],
    metal::texture2d<float, metal::access::sample> front [[texture(4)]],
    metal::texture2d<float, metal::access::sample> back [[texture(5)]],
    constant Foreground_estimate& parameters [[buffer(0)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
    const uint2 position = grid_position();
    const float2 texel = 1.0F / float2(texture_extent(foreground));
    const float2 uv = shading::sample_position(position) * texel;
    const float3 color = unpremultiply(source.sample(smooth, uv)).rgb;
    const float alpha = metal::saturate(matte.sample(smooth, uv).r);
    const auto solved = [&] {
        const auto beside = [&](const float2 step) {
            const float2 at = uv + step * texel;
            const float weight = metal::fma(parameters.edge_weight, metal::abs(matte.sample(smooth, at).r - alpha), parameters.smoothness);
            return weight * metal::float2x4(float4(front.sample(smooth, at).rgb, 1.0F), back.sample(smooth, at));
        };
        const metal::float2x4 around = beside(float2(-1.0F, 0.0F)) + beside(float2(1.0F, 0.0F)) + beside(float2(0.0F, -1.0F)) + beside(float2(0.0F, 1.0F));
        const float weight = around[0].a;
        const float2 share(alpha, 1.0F - alpha);
        const metal::float2x3 mean(around[0].rgb / weight, around[1].rgb / weight);
        const float3 step = (color - mean * share) / (weight + metal::length_squared(share));
        return mean + metal::float2x3(share.x * step, share.y * step);
    };
    const metal::float2x3 found = parameters.refined != 0U ? solved() : metal::float2x3(color, color);
    const float3 least = metal::min(color, 0.0F);
    foreground.write(float4(metal::max(found[0], least), 1.0F), position);
    background.write(float4(metal::max(found[1], least), 1.0F), position);
}

[[kernel]] void imaging_foreground_matted(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> foreground [[texture(1)]],
    metal::texture2d<float, metal::access::read> matte [[texture(2)]]) {
    const uint2 position = grid_position();
    const float alpha = metal::saturate(matte.read(position).r);
    output.write(float4(foreground.read(position).rgb * alpha, alpha), position);
}
