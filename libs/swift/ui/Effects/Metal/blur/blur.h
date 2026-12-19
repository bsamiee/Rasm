#pragma once

#include <metal_stdlib>

#include "graphics/effects/blur.h"
#include "graphics/shading/color.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/primitives.h"
#include "surface.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Blur_footprint {
    float2 position;
    float radius;
    float taps;
    float sigma;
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
        const auto covered = [&] {
            const float2 local = point - domain.bounds.xy;
            const float2 within = metal::saturate(0.5F + metal::min(local, domain.bounds.zw - local) / domain.texel);
            return weight * within.x * within.y;
        };
        const float shown = domain.edge == shader_blur_edge_clamp ? weight : covered();
        return metal::float2x4(shown > 0.0F ? float4(sample(point)) * shown : float4(0.0F), float4(domain.edge == shader_blur_edge_normalize ? shown : weight));
    };
}

static inline auto disc_texels(const float radius, const float texel) -> float {
    const float side = 2.0F * metal::ceil(radius / texel) + 1.0F;
    return side * side;
}

template <typename Tap>
[[gnu::always_inline]] static inline auto blur_spiral(const Tap tap, const Blur_footprint footprint, const float texel) -> float4 {
    const float2 heading = dithered_bearing(footprint.position);
    const float count = metal::min(metal::max(footprint.taps, 1.0F), disc_texels(footprint.radius, texel));
    const metal::float2x4 gathered =
        radial_sum(tap(footprint.position, 1.0F), footprint.radius * heading, math_golden_angle, count, [&](const float2 spoke, const float index) __attribute__((always_inline)) {
            const float area = (index + 1.0F) / count;
            return tap(footprint.position + spoke * metal::fast::sqrt(area), gaussian_weight(area, footprint.sigma));
        });
    return blur_average(gathered);
}

template <typename Tap>
[[gnu::always_inline]] static inline auto blur_gaussian(const Tap tap, const Blur_footprint footprint, const Blur_axis axis) -> float4 {
    const float count = metal::min(metal::ceil(footprint.radius / axis.texel), footprint.taps * axis.stride);
    const float spacing = footprint.radius / metal::max(count, 1.0F);
    const auto gathered = [&](const uint tap_index, const metal::float2x4 sum) {
        const float index = float(tap_index);
        const float2 steps(index, metal::min(index + axis.stride - 1.0F, count));
        const float2 weights = gaussian_weight(steps * steps, footprint.sigma / spacing) * float2(1.0F, steps.y - steps.x);
        const float weight = weights.x + weights.y;
        const float2 offset = axis.direction * (spacing * (index + weights.y / metal::max(weight, FLT_MIN)));
        return sum + tap(footprint.position + offset, weight) + tap(footprint.position - offset, weight);
    };
    return blur_average(fold(1U, uint(count) + 1U, uint(axis.stride), tap(footprint.position, 1.0F), gathered));
}

template <typename Tap>
[[gnu::always_inline]] static inline auto blur_streak(const Tap tap, const float2 position, const float2 axis, const float pixel, const float taper, const float taps) -> float4 {
    const float count = metal::clamp(metal::ceil(metal::fast::length(axis) / metal::max(pixel, FLT_MIN)), 1.0F, taps);
    const auto exposure = [&](const uint index, const metal::float2x4 sum) {
        const float time = (2.0F * float(index) + 1.0F) / count - 1.0F;
        return sum + tap(position + time * axis, 1.0F - taper * metal::abs(time));
    };
    return blur_average(count > 1.0F ? fold(0U, uint(metal::ceil(count)), 1U, metal::float2x4(0.0F), exposure) : tap(position, 1.0F));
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
    const float steps = metal::ceil(metal::fast::length(axis) / (0.5F * bands * metal::max(pixel, FLT_MIN)));
    const float count = metal::max(1.0F, metal::min(bands * steps, metal::floor(taps)));
    const float spacing = bands / count;
    const auto integrated = [&](const uint index, const metal::float2x4 sum) {
        const float lambda = (float(index) + 0.5F) * spacing;
        const uint band = metal::min(uint(lambda), last_band);
        const float3 weight = metal::mix(optical_cie_d65_weights[band], optical_cie_d65_weights[band + 1U], lambda - float(band));
        const metal::float2x4 sample = tap(position + axis * (2.0F * lambda / bands - 1.0F), 1.0F);
        const float4 spectral(weight, 1.0F);
        return metal::float2x4(metal::fma(sample[0], spectral, sum[0]), metal::fma(sample[1], spectral, sum[1]));
    };
    const float4 color = blur_average(fold(0U, uint(count), 1U, metal::float2x4(0.0F), integrated));
    return float4(color.rgb, metal::saturate(color.a));
}

static inline auto blur_tint(const float4 color, const shader_backdrop_blur backdrop, const float4 tint) -> float4 {
    const float3 saturated = backdrop.brightness * metal::mix(float3(rec709_luma(color.rgb)), color.rgb, backdrop.saturation);
    return float4(metal::mix(saturated, tint.rgb * color.a, tint.a), color.a);
}
