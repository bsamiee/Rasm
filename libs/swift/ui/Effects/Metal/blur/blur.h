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

static inline auto blur_mask_coverage(const shader_mask_blur mask, const float2 position, const float4 bounds) -> float {
    const float2 local = position - bounds.xy - mask.center * bounds.zw;
    const float feather = metal::max(mask.feather * metal::min(bounds.z, bounds.w), 1.0F);
    const float distance = sdf_continuous_squircle(local, metal::max(mask.half_extent, 0.05F) * bounds.zw, mask.corner) / feather;
    return mask.inverted != 0U ? metal::saturate(1.0F - distance) : metal::smoothstep(-0.5F, 0.5F, distance);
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
static inline auto blur_directional(const Tap tap, const shader_directional_blur blur, const float2 position, const float4 bounds) -> float4 {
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
    const float2 axis = blur.radius * course();
    const float jitter = ign_dither(position) - 0.5F;
    const auto smeared = [&](const auto& self, const float index, const float4 sum) -> float4 {
        const float progress = 2.0F * (index + 0.5F + jitter) / blur.taps - 1.0F;
        return index < blur.taps ? self(self, index + 1.0F, sum + tap(position + progress * axis)) : sum / blur.taps;
    };
    return smeared(smeared, 0.0F, float4(0.0F));
}

template <typename Tap>
static inline auto blur_spectral(const Tap tap, const float2 position, const float2 axis) -> float4 {
    const auto dispersed = [&](const auto... band) { return (... + (tap(position + axis * (float(band) * 0.5F - 1.0F)) * float4(optical_cie_d65_weights[band], 0.2F))); };
    const float4 color = dispersed(0U, 1U, 2U, 3U, 4U);
    return float4(color.rgb, metal::saturate(color.a));
}

static inline auto blur_tint(const float4 color, const float saturation, const float4 tint) -> float4 {
    const float3 saturated = metal::mix(float3(rec709_luma(color.rgb)), color.rgb, saturation);
    return float4(metal::mix(saturated, tint.rgb * color.a, tint.a), color.a);
}
