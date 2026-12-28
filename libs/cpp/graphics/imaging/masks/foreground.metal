#include "foreground.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_foreground_estimate(metal::texture2d<float, metal::access::write> subject [[texture(0)]],
    metal::texture2d<float, metal::access::write> backdrop [[texture(1)]],
    metal::texture2d<float, metal::access::write> cutout [[texture(2)]],
    metal::texture2d<float> picture [[texture(3)]],
    metal::texture2d<float> matte [[texture(4)]],
    metal::texture2d<float> front [[texture(5)]],
    metal::texture2d<float> back [[texture(6)]],
    constant imaging_foreground& settings [[buffer(0)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
    const uint2 position = grid_position();
    const float2 texel = 1.0F / float2(texture_extent(subject));
    const float2 uv = shading::sample_position(position) * texel;
    const float3 color = unpremultiply(picture.sample(smooth, uv)).rgb;
    const float alpha = metal::saturate(matte.sample(smooth, uv).r);
    const auto solved = [&] {
        const auto beside = [&](const float2 step) {
            const float2 at = uv + step * texel;
            const float weight = metal::fma(settings.edge_weight, metal::abs(matte.sample(smooth, at).r - alpha), settings.smoothness);
            return weight * metal::float2x4(float4(front.sample(smooth, at).rgb, 1.0F), back.sample(smooth, at));
        };
        const metal::float2x4 around = beside(float2(-1.0F, 0.0F)) + beside(float2(1.0F, 0.0F)) + beside(float2(0.0F, -1.0F)) + beside(float2(0.0F, 1.0F));
        const float weight = around[0].a;
        const float2 share(alpha, 1.0F - alpha);
        const metal::float2x3 mean(around[0].rgb / weight, around[1].rgb / weight);
        const float3 step = (color - mean * share) / (weight + metal::length_squared(share));
        return mean + metal::float2x3(share.x * step, share.y * step);
    };
    const metal::float2x3 found = metal::is_null_texture(front) ? metal::float2x3(color, color) : solved();
    const float3 least = metal::min(color, 0.0F);
    const float4 shown(metal::max(found[0], least), 1.0F);
    subject.write(shown, position);
    backdrop.write(float4(metal::max(found[1], least), 1.0F), position);
    write_bound(cutout, shown * alpha, position);
}
