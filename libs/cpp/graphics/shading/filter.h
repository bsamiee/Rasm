#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/shading/color.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename T>
static inline auto gaussian_weight(const T squared, const float sigma) -> T {
    return metal::fast::exp2(squared * (-0.5F * M_LOG2E_F / (sigma * sigma)));
}

static inline auto karis_weight(const float4 color) -> float {
    const float luma = metal::max(rec709_luma(color.rgb), 0.0F);
    return 1.0F / (1.0F + luma);
}

template <typename Sampler>
[[gnu::always_inline]] static inline auto karis_downsample_13(const Sampler sample_fn, const float2 uv, const float2 texel_size, const bool apply_karis) -> float4 {
    const auto tap = [&](const float x, const float y) { return sample_fn(uv + float2(x, y) * texel_size); };
    const float4 a = tap(-2.0F, -2.0F);
    const float4 b = tap(0.0F, -2.0F);
    const float4 c = tap(2.0F, -2.0F);
    const float4 f = tap(-2.0F, 0.0F);
    const float4 g = sample_fn(uv);
    const float4 h = tap(2.0F, 0.0F);
    const float4 k = tap(-2.0F, 2.0F);
    const float4 l = tap(0.0F, 2.0F);
    const float4 m = tap(2.0F, 2.0F);
    const float4 g0 = 0.25F * (tap(-1.0F, -1.0F) + tap(1.0F, -1.0F) + tap(-1.0F, 1.0F) + tap(1.0F, 1.0F));
    const float4 g1 = 0.25F * (a + b + f + g);
    const float4 g2 = 0.25F * (b + c + g + h);
    const float4 g3 = 0.25F * (f + g + k + l);
    const float4 g4 = 0.25F * (g + h + l + m);
    const auto averaged = [&](const auto weight) {
        const float w0 = 0.5F * weight(g0);
        const float w1 = 0.125F * weight(g1);
        const float w2 = 0.125F * weight(g2);
        const float w3 = 0.125F * weight(g3);
        const float w4 = 0.125F * weight(g4);
        return (g0 * w0 + (g1 * w1 + g2 * w2 + g3 * w3 + g4 * w4)) * (1.0F / (w0 + (w1 + w2 + w3 + w4)));
    };
    return apply_karis ? averaged([](const float4 group) { return karis_weight(group); }) : averaged([](const float4) { return 1.0F; });
}

template <typename Sampler>
[[gnu::always_inline]] static inline auto kawase_downsample_5(const Sampler sample_fn, const float2 uv, const float2 halfpixel, const float offset) -> float4 {
    const float2 d = halfpixel * (1.0F + offset);
    return 0.5F * sample_fn(uv) + 0.125F * (sample_fn(uv - d) + sample_fn(uv + d) + sample_fn(uv + float2(d.x, -d.y)) + sample_fn(uv + float2(-d.x, d.y)));
}

template <typename Sampler>
[[gnu::always_inline]] static inline auto kawase_upsample_8(const Sampler sample_fn, const float2 uv, const float2 halfpixel, const float offset) -> float4 {
    const float2 d = halfpixel * (1.0F + offset);
    return (sample_fn(uv + float2(-d.x * 2.0F, 0.0F)) + sample_fn(uv + float2(-d.x, d.y)) * 2.0F + sample_fn(uv + float2(0.0F, d.y * 2.0F)) + sample_fn(uv + d) * 2.0F
            + sample_fn(uv + float2(d.x * 2.0F, 0.0F)) + sample_fn(uv + float2(d.x, -d.y)) * 2.0F + sample_fn(uv + float2(0.0F, -d.y * 2.0F)) + sample_fn(uv - d) * 2.0F)
           * (1.0F / 12.0F);
}

template <typename Sum, typename Spoke, typename Term>
[[gnu::always_inline]] static inline auto radial_sum(const Sum start, const Spoke spoke, const float angle, const float count, const Term term) -> Sum {
    const metal::float2x2 turn = rotation(angle);
    const auto added = [&](const auto& self, const Sum held, const Spoke at, const float index) -> Sum {
        return index < count ? self(self, held + term(at, index), turn * at, index + 1.0F) : held;
    };
    return added(added, start, spoke, 0.0F);
}

#endif
