#pragma once

#include <metal_stdlib>

#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/optics.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Blur_edge : uint {
    transparent = 0U,
    clamp = 1U,
    normalize = 2U,
};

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
    Blur_edge edge;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Sample>
static inline auto blur_taps(const Sample sample, const Blur_domain domain) {
    return [=](const float2 point, const float weight) __attribute__((always_inline)) {
        const float2 local = point - domain.bounds.xy;
        const bool inside = metal::all(local >= 0.0F) && metal::all(local < domain.bounds.zw);
        const float4 color = inside || domain.edge == Blur_edge::clamp ? float4(sample(point)) : float4(0.0F);
        return metal::float2x4(color * weight, float4(inside || domain.edge != Blur_edge::normalize ? weight : 0.0F));
    };
}

static inline auto blur_average(const metal::float2x4 sum) -> float4 { return sum[0] / metal::max(sum[1].x, FLT_MIN); }

static inline auto blur_mask_coverage(const float2 local, const float2 extent, const float4 shape, const bool inverted) -> float {
    const float feather = metal::max(shape.w * metal::min(extent.x, extent.y), 1.0F);
    const float distance = sdf_continuous_squircle(local, metal::max(shape.xy, 0.05F) * extent, shape.z) / feather;
    return metal::select(metal::smoothstep(-0.5F, 0.5F, distance), metal::saturate(1.0F - distance), inverted);
}

template <typename Tap>
[[gnu::always_inline]] static inline auto blur_spiral(const Tap tap, const Blur_footprint footprint) -> float4 {
    const float turn = 2.0F * ign_dither(footprint.position);
    const float2 heading = float2(metal::fast::cospi(turn), metal::fast::sinpi(turn));
    const metal::float2x4 gathered =
        radial_sum(tap(footprint.position, footprint.center_weight), footprint.radius * heading, math_golden_angle, footprint.taps, [&](const float2 spoke, const float index) {
            const float area = (index + 1.0F) / footprint.taps;
            return tap(footprint.position + spoke * metal::fast::sqrt(area), gaussian_weight(area, footprint.sigma));
        });
    return blur_average(gathered);
}

template <typename Tap>
[[gnu::always_inline]] static inline auto blur_gaussian(const Tap tap, const Blur_footprint footprint, const float3 sampling) -> float4 {
    const float count = metal::min(metal::ceil(footprint.radius / sampling.z), footprint.taps);
    const float spacing = footprint.radius / metal::max(count, 1.0F);
    const auto gathered = [&](const auto& self, const float index, const metal::float2x4 sum) -> float4 {
        if (index <= count) {
            const float distance = index * spacing;
            const float2 offset = sampling.xy * distance;
            const float width = distance / footprint.sigma;
            const float weight = gaussian_weight(width * width, 1.0F);
            [[clang::musttail]] return self(self, index + 1.0F, sum + tap(footprint.position + offset, weight) + tap(footprint.position - offset, weight));
        }
        return blur_average(sum);
    };
    return gathered(gathered, 1.0F, tap(footprint.position, footprint.center_weight));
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
    return blur_average(group(at(-1.0F, -1.0F) + at(1.0F, -1.0F) + at(-1.0F, 1.0F) + at(1.0F, 1.0F), 0.5F) + group(a + b + f + g, 0.125F) + group(b + c + g + h, 0.125F) + group(f + g + k + l, 0.125F)
                        + group(g + h + l + m, 0.125F));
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

template <typename Tap>
static inline auto blur_directional(const Tap tap, const float2 position, const float4 bounds, const float4 axis_options, const uint mode, const float count) -> float4 {
    const float2 local = position - bounds.xy - axis_options.yz * bounds.zw;
    const float2 zoom = local / metal::max3(metal::fast::length(local), metal::fast::length(bounds.zw) * 0.5F, 1.0F);
    const float2 axis = axis_options.x * (metal::float3x2(bearing(axis_options.w), zoom, float2(-zoom.y, zoom.x)) * float3(mode == uint3(0U, 1U, 2U)));
    const float jitter = ign_dither(position) - 0.5F;
    const auto smeared = [&](const auto& self, const float index, const float4 sum) -> float4 {
        const float progress = 2.0F * (index + 0.5F + jitter) / count - 1.0F;
        return index < count ? self(self, index + 1.0F, sum + tap(position + progress * axis)) : sum / count;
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
