#pragma once

#include <metal_stdlib>

#include "graphics/effects/blur.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/optics.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Blur_footprint {
    float2 position;
    float radius;
    float taps;
    float sigma;
    float center_weight;
};

struct Blur_domain {
    float4 bounds;
    float2 texel;
    shader_blur_edge edge;
};

struct Blur_axis {
    float2 direction;
    float texel;
    float stride;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Sample>
static inline auto blur_taps(const Sample sample, const Blur_domain domain) {
    return [=](const float2 point, const float weight) __attribute__((always_inline)) {
        const float2 local = point - domain.bounds.xy;
        const float2 within = metal::saturate(0.5F + metal::min(local, domain.bounds.zw - local) / domain.texel);
        const float covered = weight * within.x * within.y;
        const float shown = domain.edge == shader_blur_edge_clamp ? weight : covered;
        return metal::float2x4(shown > 0.0F ? float4(sample(point)) * shown : float4(0.0F), float4(domain.edge == shader_blur_edge_normalize ? covered : weight));
    };
}

template <typename Tap>
[[gnu::always_inline]] static inline auto blur_spiral(const Tap tap, const Blur_footprint footprint) -> float4 {
    const float turn = 2.0F * ign_dither(footprint.position);
    const float2 heading = float2(metal::fast::cospi(turn), metal::fast::sinpi(turn));
    const metal::float2x4 gathered = radial_sum(
        tap(footprint.position, footprint.center_weight), footprint.radius * heading, math_golden_angle, footprint.taps, [&](const float2 spoke, const float index) __attribute__((always_inline)) {
            const float area = (index + 1.0F) / footprint.taps;
            return tap(footprint.position + spoke * metal::fast::sqrt(area), gaussian_weight(area, footprint.sigma));
        });
    return blur_average(gathered);
}

template <typename Tap>
[[gnu::always_inline]] static inline auto blur_gaussian(const Tap tap, const Blur_footprint footprint, const Blur_axis axis) -> float4 {
    const float count = metal::min(metal::ceil(footprint.radius / axis.texel), footprint.taps * axis.stride);
    const float spacing = footprint.radius / metal::max(count, 1.0F);
    const auto gathered = [&](const auto& self, const float index, const metal::float2x4 sum) -> float4 {
        const float2 steps(index, metal::min(index + axis.stride - 1.0F, count));
        const float2 weights = gaussian_weight(steps * steps, footprint.sigma / spacing) * float2(1.0F, steps.y - steps.x);
        const float weight = weights.x + weights.y;
        const float2 offset = axis.direction * (spacing * (index + weights.y / metal::max(weight, FLT_MIN)));
        return index <= count ? self(self, index + axis.stride, sum + tap(footprint.position + offset, weight) + tap(footprint.position - offset, weight)) : blur_average(sum);
    };
    return gathered(gathered, 1.0F, tap(footprint.position, footprint.center_weight));
}

template <typename Tap>
[[gnu::always_inline]] static inline auto blur_streak(const Tap tap, const float2 position, const float2 axis, const float pixel, const float taper, const float taps) -> float4 {
    const float count = metal::clamp(metal::ceil(metal::fast::length(axis) / metal::max(pixel, FLT_MIN)), 1.0F, taps);
    const auto exposure = [&](const auto& self, const float index, const metal::float2x4 sum) -> float4 {
        const float time = (2.0F * index + 1.0F) / count - 1.0F;
        return index < count ? self(self, index + 1.0F, sum + tap(position + time * axis, 1.0F - taper * metal::abs(time))) : blur_average(sum);
    };
    return count > 1.0F ? exposure(exposure, 0.0F, metal::float2x4(0.0F)) : blur_average(tap(position, 1.0F));
}

static inline auto blur_direction(const shader_directional_blur blur, const float2 position, const float4 bounds) -> float2 {
    const float2 local = position - bounds.xy - blur.center * bounds.zw;
    const float2 zoom = local / metal::max3(metal::fast::length(local), metal::fast::length(bounds.zw) * 0.5F, 1.0F);
    const auto course = [&]() -> float2 {
        switch (blur.smear) {
        case shader_smear_straight:
            return bearing(blur.angle);
        case shader_smear_zoom:
            return zoom;
        case shader_smear_spin:
            return float2(-zoom.y, zoom.x);
        }
    };
    return blur.radius * course();
}

template <typename Tap>
[[gnu::always_inline]] static inline auto blur_spectral(const Tap tap, const float2 position, const float2 axis, const float pixel, const float taps) -> float4 {
    constexpr uint last_band = optical_band_count - 2U;
    constexpr float bands = float(last_band + 1U);
    const float steps = metal::clamp(metal::ceil(metal::fast::length(axis) / (0.5F * bands * metal::max(pixel, FLT_MIN))), 1.0F, metal::max(1.0F, metal::floor(taps / bands)));
    const float inverse = 1.0F / steps;
    const auto integrated = [&](const auto& self, const float index, const float4 radiance, const float4 weights) __attribute__((always_inline)) -> float4 {
        const float lambda = (index + 0.5F) * inverse;
        const uint band = metal::min(uint(lambda), last_band);
        const float3 weight = metal::mix(optical_cie_d65_weights[band], optical_cie_d65_weights[band + 1U], lambda - float(band));
        const metal::float2x4 sample = tap(position + axis * (2.0F * lambda / bands - 1.0F), 1.0F);
        const float4 spectral(weight, 1.0F);
        const float4 color = metal::fma(sample[0], spectral, radiance);
        const float4 coverage = metal::fma(sample[1], spectral, weights);
        return index + 1.0F < bands * steps ? self(self, index + 1.0F, color, coverage) : color / metal::max(coverage, float4(FLT_MIN));
    };
    const float4 color = integrated(integrated, 0.0F, float4(0.0F), float4(0.0F));
    return float4(color.rgb, metal::saturate(color.a));
}

static inline auto blur_tint(const float4 color, const shader_backdrop_blur backdrop, const float4 tint) -> float4 {
    const float3 saturated = backdrop.brightness * metal::mix(float3(rec709_luma(color.rgb)), color.rgb, backdrop.saturation);
    return float4(metal::mix(saturated, tint.rgb * color.a, tint.a), color.a);
}
