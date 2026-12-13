#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "color.h"
#include "primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename T>
static inline auto gaussian_weight(const T squared, const float sigma) -> T {
    return metal::fast::exp2(squared * (-0.5F * M_LOG2E_F / (sigma * sigma)));
}

static inline auto karis_weight(const float4 color) -> float {
    const float luma = metal::max(rec709_luma(color.rgb), 0.0F);
    return 1.0F / (1.0F + luma);
}

static inline auto blur_average(const metal::float2x4 sum) -> float4 { return sum[0] / metal::max(sum[1].x, FLT_MIN); }

template <typename Sample>
static inline auto weighted_blur_samples(const Sample sample) {
    return [=](const float2 point, const float weight) __attribute__((always_inline)) { return metal::float2x4(float4(sample(point)) * weight, float4(weight)); };
}

template <typename Tap, typename Weight>
[[gnu::always_inline]] static inline auto blur_karis(const Tap tap, const float2 position, const float2 spacing, const Weight response) -> float4 {
    const auto at = [&](const float x, const float y) { return tap(position + float2(x, y) * spacing, 0.25F); };
    const auto a = at(-2.0F, -2.0F);
    const auto b = at(0.0F, -2.0F);
    const auto c = at(2.0F, -2.0F);
    const auto f = at(-2.0F, 0.0F);
    const auto g = at(0.0F, 0.0F);
    const auto h = at(2.0F, 0.0F);
    const auto k = at(-2.0F, 2.0F);
    const auto l = at(0.0F, 2.0F);
    const auto m = at(2.0F, 2.0F);
    const auto group = [&](const metal::float2x4 sum, const float weight) { return sum * (weight * response(blur_average(sum))); };
    const auto center = at(-1.0F, -1.0F) + at(1.0F, -1.0F) + at(-1.0F, 1.0F) + at(1.0F, 1.0F);
    return blur_average(group(center, 0.5F) + group(a + b + f + g, 0.125F) + group(b + c + g + h, 0.125F) + group(f + g + k + l, 0.125F) + group(g + h + l + m, 0.125F));
}

template <bool Upsample, typename Tap>
[[gnu::always_inline]] static inline auto blur_kawase(const Tap tap, const float2 position, const float2 spacing) -> float4 {
    const auto ring = [&](const auto... corners) {
        return (...
                + (tap(position + float2(corners) * spacing, Upsample ? 2.0F : 1.0F)
                    + (Upsample ? tap(position + float2(corners.x - corners.y, corners.x + corners.y) * spacing, 1.0F) : metal::float2x4(0.0F))));
    };
    const auto neighbors = ring(int2(-1, -1), int2(1, -1), int2(1, 1), int2(-1, 1));
    return blur_average(Upsample ? neighbors : neighbors + tap(position, 4.0F));
}

template <typename Sampler>
[[gnu::always_inline]] static inline auto karis_downsample_13(const Sampler sample, const float2 uv, const float2 texel_size, const bool apply_karis) -> float4 {
    return blur_karis(weighted_blur_samples(sample), uv, texel_size, [&](const float4 group) { return apply_karis ? karis_weight(group) : 1.0F; });
}

template <typename Sampler>
[[gnu::always_inline]] static inline auto kawase_downsample_5(const Sampler sample, const float2 uv, const float2 halfpixel, const float offset) -> float4 {
    return blur_kawase<false>(weighted_blur_samples(sample), uv, halfpixel * (1.0F + offset));
}

template <typename Sampler>
[[gnu::always_inline]] static inline auto kawase_upsample_8(const Sampler sample, const float2 uv, const float2 halfpixel, const float offset) -> float4 {
    return blur_kawase<true>(weighted_blur_samples(sample), uv, halfpixel * (1.0F + offset));
}

template <typename Sum, typename Spoke, typename Term>
[[gnu::always_inline]] static inline auto radial_sum(const Sum start, const Spoke spoke, const float angle, const float count, const Term term) -> Sum {
    const metal::float2x2 turn = rotation(angle);
    const auto added = [&](const auto& self, const Sum held, const Spoke at, const float index) -> Sum { return index < count ? self(self, held + term(at, index), turn * at, index + 1.0F) : held; };
    return added(added, start, spoke, 0.0F);
}

#endif
