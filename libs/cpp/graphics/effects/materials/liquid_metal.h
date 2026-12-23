#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/field.h"
#include "graphics/effects/materials/profiles.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

struct Liquid_metal {
    shader_liquid_metal record;

    auto operator()(const Material_field field, const Surface_location at, const float4 source) const -> Surface_material {
        const float inradius = metal::min(record.half_extent.x, record.half_extent.y);
        const float radius = metal::clamp(record.radius, 0.0F, inradius);
        const bool solid = record.masked == 0U;
        const auto axes = rotation(math_tau * field.drawn(float2(0.0F), 0U).x);
        constexpr float2 frequency(1.0F, 2.0F);
        const float2 amplitude = 1.0F / frequency;
        const float2 share = amplitude / (amplitude.x + amplitude.y);
        const float2 dispersion = frequency * metal::sqrt(frequency);
        const float time = field.finish.time * record.speed;
        const float limit = metal::min(record.displacement, record.flow_scale / math_tau);
        const auto cell = [&](const Surface_location site) {
            const float2 reach = metal::abs(site.point.xy - record.center) - record.half_extent + radius;
            const float2 outward = metal::max(reach, 0.0F);
            const float norm = metal::length(outward);
            const float2 nearest(reach.x >= reach.y, reach.y > reach.x);
            const float2 normal = metal::copysign(safe_div(outward, float2(norm), nearest), site.point.xy - record.center);
            const float distance = norm + metal::min(metal::max(reach.x, reach.y), 0.0F) - radius;
            const float2 cap_gradient = solid ? safe_div(-normal, float2(inradius)) : float2(0.0F);
            const float cap_position = solid ? safe_div(-distance, inradius) : metal::saturate(source.a);
            const float2 cap_steps = site.differential(float3(cap_gradient, 0.0F));
            const float3 inside = box_positive(cap_position, cap_steps);
            const float3 beyond = box_positive(cap_position - 1.0F, cap_steps);
            const float coverage = solid ? metal::saturate(inside.x) : 1.0F;
            const auto flow = [&] {
                const float dome = metal::saturate(safe_div(2.0F * inside.y - inside.z + beyond.z, coverage));
                const float cap_slope = safe_div(2.0F * (inside.x - inside.y + beyond.y), coverage);
                const float cap_second = safe_div(4.0F * (inside.x - 2.0F * inside.y + inside.z - beyond.z), coverage);
                const float2 p = site.point.xy / record.flow_scale;
                const float visibility = detail_weight(planar_width(site) / record.flow_scale);
                const float4 current = visibility > 0.0F ? visibility * gradient_noise_slope(float3(p - axes[0] * time, time), field.finish.seed) : float4(0.0F);
                const float2 position = p * axes;
                const float2 phase =
                    float2(period_product(frequency.x, position.x) - period_product(dispersion.x, time), period_product(frequency.y, position.y) - period_product(dispersion.y, time)) + current.w;
                const float2 a = (frequency.x * axes[0] + current.xy) / record.flow_scale;
                const float2 b = (frequency.y * axes[1] + current.xy) / record.flow_scale;
                const float2 u = site.differential(float3(a, 0.0F));
                const float2 v = site.differential(float3(b, 0.0F));
                const auto crest = Wave_moments::sampled(phase.x, u);
                const auto ripple = Wave_moments::sampled(phase.y, v);
                const float wave = metal::dot(share, float2(crest.height, ripple.height));
                const float level = record.displacement + 2.0F * dome * limit * wave;
                const float gain = dome * dome * limit;
                const metal::float2x2 slopes((share.x * math_tau * gain) * a, (share.y * math_tau * gain) * b);
                const float2 slope = (level * cap_slope) * cap_gradient + slopes * float2(crest.slope, ripple.slope);
                const float covariance = sine_covariance(phase, u, v, crest, ripple);
                const float wave_variance = slope_moment(slopes, float2(crest.variance, ripple.variance), covariance).x;
                const float cap_variance = metal::max(cap_second - cap_slope * cap_slope, 0.0F) * metal::length_squared(level * cap_gradient);
                const float height = record.displacement * dome + gain * wave;
                return coverage * metal::float2x4(float4(height, slope, metal::length_squared(slope) + wave_variance + cap_variance), float4(1.0F, dome, wave, current.w));
            };
            return coverage > 0.0F ? flow() : metal::float2x4(0.0F);
        };
        const float span = planar_width(at);
        const float refine = solid ? metal::smoothstep(0.125F, 0.25F, safe_div(span, inradius)) : 0.0F;
        const auto sample = split_footprint(at, refine, cell);
        const float4 relief = sample[0];
        const float4 features = sample[1];
        const float coverage = features.x;
        const float2 slope = safe_div(relief.yz, float2(coverage));
        const float variance = metal::max(safe_div(relief.w, coverage) - metal::length_squared(slope), 0.0F);
        return field.built(float4(record.tint.rgb, record.tint.a * coverage),
            relief.x,
            variance_roughness(field.finish.roughness, 0.5F * variance),
            float4(solid ? coverage : source.a, features.y, safe_div(features.zw, float2(coverage))),
            float2(1.0F, 0.0F),
            1.0F,
            1.0F,
            float3(relief.yz, 0.0F));
    }
};

static inline auto material_source_coverage(const device Liquid_metal& pattern, const float4 source) -> float { return pattern.record.masked != 0U ? source.a : 1.0F; }

static inline auto analytic_height(const Liquid_metal pattern) -> bool { return pattern.record.masked == 0U; }

#endif
