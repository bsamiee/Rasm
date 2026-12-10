#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "metal/shaders/shared/msl/color.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto karis_weight(const float4 color) -> float {
    const float luma = metal::max(metal::dot(color.rgb, color_rec709_luma), 0.0F);
    return 1.0F / (1.0F + luma);
}

template <typename Sampler>
inline auto karis_downsample_13(const Sampler sample_fn, const float2 uv, const float2 texel_size, const bool apply_karis = true) -> float4 {
    const float4 a = sample_fn(uv + float2(-2.0F, -2.0F) * texel_size);
    const float4 b = sample_fn(uv + float2(0.0F, -2.0F) * texel_size);
    const float4 c = sample_fn(uv + float2(2.0F, -2.0F) * texel_size);
    const float4 d = sample_fn(uv + float2(-1.0F, -1.0F) * texel_size);
    const float4 e = sample_fn(uv + float2(1.0F, -1.0F) * texel_size);
    const float4 f = sample_fn(uv + float2(-2.0F, 0.0F) * texel_size);
    const float4 g = sample_fn(uv);
    const float4 h = sample_fn(uv + float2(2.0F, 0.0F) * texel_size);
    const float4 i = sample_fn(uv + float2(-1.0F, 1.0F) * texel_size);
    const float4 j = sample_fn(uv + float2(1.0F, 1.0F) * texel_size);
    const float4 k = sample_fn(uv + float2(-2.0F, 2.0F) * texel_size);
    const float4 l = sample_fn(uv + float2(0.0F, 2.0F) * texel_size);
    const float4 m = sample_fn(uv + float2(2.0F, 2.0F) * texel_size);

    const float4 g0 = 0.25F * (d + e + i + j);
    const float4 g1 = 0.25F * (a + b + f + g);
    const float4 g2 = 0.25F * (b + c + g + h);
    const float4 g3 = 0.25F * (f + g + k + l);
    const float4 g4 = 0.25F * (g + h + l + m);
    const float4 uniform_avg = 0.5F * g0 + 0.125F * (g1 + g2 + g3 + g4);
    const float w0 = 0.5F * karis_weight(g0);
    const float w1 = 0.125F * karis_weight(g1);
    const float w2 = 0.125F * karis_weight(g2);
    const float w3 = 0.125F * karis_weight(g3);
    const float w4 = 0.125F * karis_weight(g4);
    const float4 karis_avg = (g0 * w0 + g1 * w1 + g2 * w2 + g3 * w3 + g4 * w4) / (w0 + w1 + w2 + w3 + w4);
    return metal::select(uniform_avg, karis_avg, apply_karis);
}

template <typename Sampler>
inline auto kawase_downsample_5(const Sampler sample_fn, const float2 uv, const float2 halfpixel, const float offset = 1.0F) -> float4 {
    const float2 d = halfpixel * (1.0F + offset);
    return 0.5F * sample_fn(uv) + 0.125F * (sample_fn(uv - d) + sample_fn(uv + d) + sample_fn(uv + float2(d.x, -d.y)) + sample_fn(uv + float2(-d.x, d.y)));
}

template <typename Sampler>
inline auto kawase_upsample_8(const Sampler sample_fn, const float2 uv, const float2 halfpixel, const float offset = 1.0F) -> float4 {
    const float2 d = halfpixel * (1.0F + offset);
    float4 sum = sample_fn(uv + float2(-d.x * 2.0F, 0.0F));
    sum += sample_fn(uv + float2(-d.x, d.y)) * 2.0F;
    sum += sample_fn(uv + float2(0.0F, d.y * 2.0F));
    sum += sample_fn(uv + float2(d.x, d.y)) * 2.0F;
    sum += sample_fn(uv + float2(d.x * 2.0F, 0.0F));
    sum += sample_fn(uv + float2(d.x, -d.y)) * 2.0F;
    sum += sample_fn(uv + float2(0.0F, -d.y * 2.0F));
    sum += sample_fn(uv + float2(-d.x, -d.y)) * 2.0F;
    return sum * (1.0F / 12.0F);
}

#endif
