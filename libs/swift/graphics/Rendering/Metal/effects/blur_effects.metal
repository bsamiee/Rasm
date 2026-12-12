#include <metal_stdlib>

#include "effects.h"
#include "graphics/shading/filter.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr metal::sampler linear_clamp(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);

}

// --- [COMPOSITION] ---------------------------------------------------------------------

template <uint Taps>
[[kernel]] void blur_pyramid(metal::texture2d<half, metal::access::write> output [[texture(0)]],
    metal::texture2d<half> input [[texture(1)]],
    constant shader_blur_uniforms& uniforms [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
#pragma METAL fp math_mode(fast)
    const auto source = [input](const float2 p) { return float4(input.sample(linear_clamp, p)); };
    const float2 uv = (float2(gid) + 0.5F) / float2(output.get_width(), output.get_height());
    const float2 texel_size = 1.0F / float2(input.get_width(), input.get_height());
    const float4 sampled = Taps == 13U  ? karis_downsample_13(source, uv, texel_size, (uniforms.flags & shader_blur_flags_no_karis) == 0U)
                           : Taps == 5U ? kawase_downsample_5(source, uv, texel_size, uniforms.radius)
                                        : kawase_upsample_8(source, uv, texel_size, uniforms.radius);
    output.write(half4(sampled), gid);
}

template [[host_name("blur_karis_downsample")]] [[kernel]] void blur_pyramid<13U>(metal::texture2d<half, metal::access::write>, metal::texture2d<half>, constant shader_blur_uniforms&, uint2);
template [[host_name("blur_kawase_downsample")]] [[kernel]] void blur_pyramid<5U>(metal::texture2d<half, metal::access::write>, metal::texture2d<half>, constant shader_blur_uniforms&, uint2);
template [[host_name("blur_kawase_upsample")]] [[kernel]] void blur_pyramid<8U>(metal::texture2d<half, metal::access::write>, metal::texture2d<half>, constant shader_blur_uniforms&, uint2);

[[kernel]] void blur_separable(metal::texture2d<half, metal::access::write> output [[texture(0)]],
    metal::texture2d<half> input [[texture(1)]],
    constant shader_blur_uniforms& uniforms [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
#pragma METAL fp math_mode(fast)
    const auto source = [input](const float2 p) { return float4(input.sample(linear_clamp, p)); };
    const float2 uv = (float2(gid) + 0.5F) / float2(output.get_width(), output.get_height());
    const float2 step = uniforms.direction * (1.0F / float2(input.get_width(), input.get_height()));
    const float radius = metal::max(uniforms.radius, 0.0F);
    const float taps = metal::min(metal::ceil(radius), float(metal::clamp(uniforms.tap_count, 1U, 32U)));
    const float spacing = radius / metal::max(taps, 1.0F);
    const float sigma = metal::max(uniforms.sigma, 0.1F);
    const auto gathered = [&](const thread auto& self, const float2 indices, const float4 sum, const float total) -> float4 {
        const float2 offsets = indices * spacing;
        const float2 weights = metal::select(float2(0.0F), gaussian_weight(offsets * offsets, sigma), indices <= taps);
        const float weight = weights.x + weights.y;
        const float2 shift = step * (offsets.x + spacing * metal::fast::divide(weights.y, metal::max(weight, FLT_MIN)));
        return indices.x <= taps && weight > FLT_MIN ? self(self, indices + 2.0F, sum + weight * (source(uv + shift) + source(uv - shift)), total + 2.0F * weight) : sum * (1.0F / total);
    };
    output.write(half4(gathered(gathered, float2(1.0F, 2.0F), source(uv), 1.0F)), gid);
}
