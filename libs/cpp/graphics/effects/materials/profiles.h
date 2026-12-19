#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/grains.h"

struct Band_profile {
    float radius;

    static auto primitive(const float t) -> float4 {
        const float q = t * t;
        return float4(t, t * (1.0F + q * (-2.0F / 3.0F + q / 5.0F)), q * (q - 2.0F), 16.0F * t * q * (1.0F / 3.0F + q * (-2.0F / 5.0F + q / 7.0F)));
    }

    static auto second(const float t) -> float4 {
        const float q = t * t;
        return float4(0.5F * q, q * (0.5F + q * (-1.0F / 6.0F + q / 30.0F)), t * q * (q / 5.0F - 2.0F / 3.0F), 16.0F * q * q * (1.0F / 12.0F + q * (-1.0F / 15.0F + q / 56.0F)));
    }

    auto operator()(const float phase, const float2 steps) const -> float4 {
        const float center = metal::fract(phase + 0.5F) - 0.5F;
        const float2 width = metal::abs(steps);
        const float narrow = metal::min(width.x, width.y);
        const float wide = metal::max(width.x, width.y);
        const float2 reach = 0.5F * float2(wide + narrow, wide - narrow);
        const float4 start = primitive(-1.0F);
        const float4 support = primitive(1.0F) - start;
        const float4 mean = radius * support;
        const auto first_residual = [&](const float x) {
            const float local = metal::fract(x + 0.5F) - 0.5F;
            const float t = metal::clamp(local / radius, -1.0F, 1.0F);
            return radius * (primitive(t) - start) - mean * (local + 0.5F);
        };
        const auto second_residual = [&](const float x) {
            const float local = metal::fract(x + 0.5F) - 0.5F;
            const float t = metal::clamp(local / radius, -1.0F, 1.0F);
            const float position = local + 0.5F;
            const float4 drift = float4(0.0F, 0.0F, 16.0F / 15.0F, 0.0F);
            const float4 integrated = radius * radius * (second(t) - second(-1.0F) - (t + 1.0F) * start) + metal::max(local - radius, 0.0F) * mean;
            return integrated - mean * (0.5F * position * position) - radius * radius * drift * position;
        };
        const auto sampled = [&] {
            const float t = metal::clamp(center / radius, -1.0F, 1.0F);
            const float q = 1.0F - t * t;
            const float slope = -4.0F * t * q;
            return float4(float(metal::abs(center) < radius), q * q, slope, slope * slope);
        };
        const auto integrated = [&] {
            const bool one_axis = narrow <= 0.002F * metal::min(wide, radius);
            const float4 moments =
                one_axis ? mean + (first_residual(center + 0.5F * wide) - first_residual(center - 0.5F * wide)) / wide
                         : mean + ((second_residual(center + reach.x) - second_residual(center + reach.y)) - (second_residual(center - reach.y) - second_residual(center - reach.x))) / (wide * narrow);
            return float4(metal::saturate(moments.xy), moments.z, metal::max(moments.w, 0.0F));
        };
        const auto interior = [&] {
            const float t = center / radius;
            const float q = t * t;
            const float2 w = width / radius;
            const float2 w2 = w * w;
            const float m2 = (w2.x + w2.y) / 12.0F;
            const float m4 = metal::dot(w2, w2) / 80.0F + w2.x * w2.y / 24.0F;
            const float m6 = metal::dot(w2 * w2, w2) / 448.0F + 0.1875F * w2.x * w2.y * m2;
            const float e2 = q + m2;
            const float e4 = q * (q + 6.0F * m2) + m4;
            const float e6 = q * (q * (q + 15.0F * m2) + 15.0F * m4) + m6;
            return float4(1.0F, 1.0F - 2.0F * e2 + e4, -4.0F * t * (1.0F - q - 3.0F * m2), 16.0F * (e2 - 2.0F * e4 + e6));
        };
        const float distance = metal::abs(center);
        const auto filtered = [&] { return distance + reach.x < radius ? interior() : distance - reach.x >= radius && distance + reach.x <= 1.0F - radius ? float4(0.0F) : integrated(); };
        return radius <= 0.0F ? float4(0.0F) : wide <= 0.002F * radius ? sampled() : filtered();
    }
};

static inline auto phase_roughness(const float binder, const float inclusion, const float fraction, const float variance) -> float {
    const float2 roughness(binder, inclusion);
    const float2 alpha = roughness * roughness;
    return metal::sqrt(metal::sqrt(metal::mix(alpha.x * alpha.x, alpha.y * alpha.y, fraction) + variance));
}

static inline auto footprint_half_plane(const float distance, const float2 steps) -> float {
    const float2 widths = metal::abs(steps);
    const float wide = metal::max(widths.x, widths.y);
    const float narrow = metal::min(widths.x, widths.y);
    const float edge = metal::abs(distance);
    const float reach = metal::max(0.0F, 0.5F * (wide + narrow) - edge);
    const float tail = 0.5F * reach * safe_div(reach, wide * narrow);
    const float covered = 0.5F - safe_div(edge, wide, 0.5F);
    const float outside = edge >= 0.5F * (wide - narrow) ? tail : covered;
    return wide > 0.0F ? distance <= 0.0F ? 1.0F - outside : outside : float(distance <= 0.0F);
}

#endif
