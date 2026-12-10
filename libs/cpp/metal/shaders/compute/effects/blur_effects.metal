#include <metal_stdlib>

#include "compute_shader_types.h"
#include "metal/shaders/shared/msl/filter.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr metal::sampler linear_clamp(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void blur_karis_downsample(metal::texture2d<half, metal::access::write> output [[texture(0)]],
                                      metal::texture2d<half, metal::access::sample> input [[texture(1)]],
                                      constant rasm_blur_uniforms& uniforms [[buffer(0)]],
                                      const uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) {
        return;
    }
    const float2 uv = (float2(gid) + 0.5F) / float2(output.get_width(), output.get_height());
    const float2 texel_size = 1.0F / float2(input.get_width(), input.get_height());
    const float4 sampled = karis_downsample_13([&](const float2 p) { return float4(input.sample(linear_clamp, p)); }, uv, texel_size, (uniforms.flags & rasm_blur_flag_no_karis) == 0U);
    output.write(half4(sampled), gid);
}

[[kernel]] void blur_kawase_downsample(metal::texture2d<half, metal::access::write> output [[texture(0)]],
                                       metal::texture2d<half, metal::access::sample> input [[texture(1)]],
                                       constant rasm_blur_uniforms& uniforms [[buffer(0)]],
                                       const uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) {
        return;
    }
    const float2 uv = (float2(gid) + 0.5F) / float2(output.get_width(), output.get_height());
    const float2 texel_size = 1.0F / float2(input.get_width(), input.get_height());
    const float4 sampled = kawase_downsample_5([&](const float2 p) { return float4(input.sample(linear_clamp, p)); }, uv, texel_size, uniforms.radius);
    output.write(half4(sampled), gid);
}

[[kernel]] void blur_kawase_upsample(metal::texture2d<half, metal::access::write> output [[texture(0)]],
                                     metal::texture2d<half, metal::access::sample> input [[texture(1)]],
                                     constant rasm_blur_uniforms& uniforms [[buffer(0)]],
                                     const uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) {
        return;
    }
    const float2 uv = (float2(gid) + 0.5F) / float2(output.get_width(), output.get_height());
    const float2 texel_size = 1.0F / float2(input.get_width(), input.get_height());
    const float4 sampled = kawase_upsample_8([&](const float2 p) { return float4(input.sample(linear_clamp, p)); }, uv, texel_size, uniforms.radius);
    output.write(half4(sampled), gid);
}

[[kernel]] void blur_separable(metal::texture2d<half, metal::access::write> output [[texture(0)]],
                               metal::texture2d<half, metal::access::sample> input [[texture(1)]],
                               constant rasm_blur_uniforms& uniforms [[buffer(0)]],
                               const uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) {
        return;
    }
    const float2 uv = (float2(gid) + 0.5F) / float2(output.get_width(), output.get_height());
    const float2 texel_size = 1.0F / float2(input.get_width(), input.get_height());
    const float2 step = uniforms.direction * texel_size;
    const int taps = int(metal::clamp(uniforms.tap_count, 1U, 32U));
    const float sigma = metal::max(uniforms.sigma, 0.5F);
    const float inv_two_sigma_sq = 0.5F / (sigma * sigma);

    float4 accum = float4(input.sample(linear_clamp, uv));
    float total_weight = 1.0F;
    for (int i = 1; i <= taps; i += 2) {
        const float o0 = float(i);
        const float w0 = metal::exp(-(o0 * o0) * inv_two_sigma_sq);
        const float o1 = float(i + 1);
        const float w1 = i + 1 <= taps ? metal::exp(-(o1 * o1) * inv_two_sigma_sq) : 0.0F;
        const float paired_weight = w0 + w1;
        const float paired_offset = o0 + w1 / metal::max(paired_weight, FLT_MIN);
        accum += paired_weight * (float4(input.sample(linear_clamp, uv + step * paired_offset)) + float4(input.sample(linear_clamp, uv - step * paired_offset)));
        total_weight += 2.0F * paired_weight;
    }
    output.write(half4(accum / total_weight), gid);
}
