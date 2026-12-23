#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/field.h"
#include "graphics/effects/materials/profiles.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Machining : uint { linear, circular, crossed };

// --- [OPERATIONS] ----------------------------------------------------------------------

template <Machining Direction>
struct Machined {
    shader_machined record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        constexpr bool circular = Direction == Machining::circular;
        constexpr bool crossed = Direction == Machining::crossed;
        const auto frame = rotation(record.angle);
        const float pitch = record.groove_spacing;
        const float2 frequency = crossed ? metal::select(float2(1.0F), record.cross_frequencies, record.cross_frequencies > 0.0F) : float2(0.0F, 1.0F);
        const auto cut = [&](const Surface_location site) {
            const float2 point = site.point.xy - record.center;
            const float radius = metal::length(point);
            const float2 radial = safe_div(point, float2(radius));
            const auto advance = [&](const metal::float2x2 axes, const float2 direction, const float distance, const float cycles, const uint seed) {
                const float2 scale = record.jitter_scale / pitch;
                const Surface_location marks{float3((point * axes) * scale, 0.0F), float3((site.dx.xy * axes) * scale, 0.0F), float3((site.dy.xy * axes) * scale, 0.0F)};
                const auto wander = [&] {
                    const float visible = record.jitter * detail_weight(marks.footprint());
                    return visible > 0.0F ? visible * gradient_noise_slope(marks.point, seed) : float4(0.0F);
                };
                const float4 jitter = record.jitter > 0.0F ? wander() : float4(0.0F);
                const float rate = cycles / pitch;
                return float3(rate * direction + cycles * (axes * (jitter.xy * scale)), period_product(distance, rate) + cycles * jitter.w);
            };
            const float2 across = site.differential(float3(-radial.y, radial.x, 0.0F));
            const float curvature = safe_div(metal::length_squared(across), 24.0F * metal::max(radius, 0.5F * planar_width(site)));
            const float3 a = advance(frame, circular ? radial : frame[1], circular ? radius + curvature : metal::dot(point, frame[1]), frequency.y, field.finish.seed);
            const float3 b = crossed ? advance(rotation(frame[1]), frame[0], metal::dot(point, frame[0]), frequency.x, branch(field.finish.seed, 1U)) : float3(0.0F);
            const float2 phase = float2(a.z, b.z) + float2(circular ? 0.0F : 0.5F, 0.5F);
            const float2 u = site.differential(float3(a.xy, 0.0F));
            const float2 v = site.differential(float3(b.xy, 0.0F));
            const auto first = circular ? Wave_moments::turned(phase.x, u) : Wave_moments::sampled(phase.x, u);
            const auto second = crossed ? Wave_moments::sampled(phase.y, v) : Wave_moments{};
            const float covariance = crossed ? sine_covariance(phase, u, v, first, second) : 0.0F;
            const float center = metal::saturate(radius / pitch);
            const float fade = circular ? metal::smoothstep(0.0F, 1.0F, center) : 1.0F;
            const float2 taper = circular ? (6.0F * center * (1.0F - center) / pitch) * radial : float2(0.0F);
            const float profile = first.height - 1.0F;
            const float height = fade * profile + second.height - float(crossed);
            const metal::float2x2 basis((math_tau * fade) * a.xy, math_tau * b.xy);
            const float2 slope = basis * float2(first.slope, second.slope) + profile * taper;
            const float2 variance(first.variance, second.variance);
            const float2 response(first.response(), second.response());
            const float3 mixed = slope_moment(basis, variance, covariance);
            const float3 grain = mixed + slope_moment(basis, 0.5F * response * response, 0.0F);
            return metal::float2x4(float4(height, slope, mixed.x + metal::length_squared(slope)), float4(grain, response.x + response.y));
        };
        const float radius = metal::length(at.point.xy - record.center);
        const float reach = chart_footprint(at).reach();
        const float bend = safe_div(reach * metal::max(1.0F, reach / pitch), radius, float(reach > 0.0F));
        const float refine = circular ? metal::smoothstep(0.25F, 0.5F, bend) : 0.0F;
        const auto sample = split_footprint(at, refine, cut);
        const float4 relief = sample[0];
        const float4 grain = sample[1];
        const float2 orientation = safe_div(grain.yz, float2(metal::max(grain.x, metal::length(grain.yz))));
        constexpr float passes = crossed ? 2.0F : 1.0F;
        const float depth = 0.5F * record.groove_depth / passes;
        const float variance = metal::max(relief.w - metal::length_squared(relief.yz), 0.0F) * depth * depth;
        return field.built(record.tint,
            depth * relief.x,
            variance_roughness(field.finish.roughness, 0.5F * variance),
            float4(0.5F * relief.x / passes, radius, metal::length(orientation), grain.w / passes),
            orientation,
            1.0F,
            0.0F,
            float3(depth * relief.yz, 0.0F));
    }
};

template <Machining Direction>
static inline auto analytic_height(const Machined<Direction>) -> bool {
    return true;
}

#endif
