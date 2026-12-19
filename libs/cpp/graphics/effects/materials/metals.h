#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/grains.h"

enum class Machining : uint { linear, circular, crossed };

struct Liquid_metal {
    shader_liquid_metal record;

    auto operator()(const Material_field field, const Surface_location at, const float4 source) const -> Surface_material {
        const bool masked = record.masked != 0U;
        const uint seed = field.finish.seed;
        const float shape = masked ? -record.radius : rounded_box(at.point.xy - record.center, record.half_extent, metal::min(record.radius, metal::min(record.half_extent.x, record.half_extent.y)));
        const float phase = field.finish.time * record.speed;
        const float2 p = at.point.xy / record.flow_scale;
        const float2 dx = at.dx.xy / record.flow_scale;
        const float2 dy = at.dy.xy / record.flow_scale;
        constexpr float warp_scale = 1.1F;
        const float width = planar_width(at);
        const float resolved = detail_weight(warp_scale * width / record.flow_scale);
        const auto warped = [&](const float3 point, const uint field_seed) {
            return resolved > 0.0F ? resolved * noise_steps({point, float3(warp_scale * dx, 0.0F), float3(warp_scale * dy, 0.0F)}, 1.0F, field_seed) : float3(0.0F);
        };
        const float3 u = warped(float3(p * warp_scale, 0.11F * phase), seed);
        const float3 v = warped(float3(p * warp_scale + 4.7F, -0.09F * phase), branch(seed, 1U));
        const auto rippled = [](const float2 point, const float2 flow) { return 1.85F * point + 0.65F * flow; };
        const Surface_location ripple_site{
            float3(rippled(p, float2(u.x, v.x)) + phase * float2(0.35F, 0.2F), 0.17F * phase), float3(rippled(dx, float2(u.y, v.y)), 0.0F), float3(rippled(dy, float2(u.z, v.z)), 0.0F)
        };
        const float ripple = filtered_fbm(ripple_site.point, ripple_site.footprint(), {2.0F, 0.52F, 2.1F}, branch(seed, 2U));
        const float span = metal::max(metal::min(record.half_extent.x, record.half_extent.y), record.radius);
        const float cushion = metal::saturate(-shape / metal::max(span, 1e-4F));
        const float dome = metal::fast::sqrt(metal::saturate(1.0F - (1.0F - cushion) * (1.0F - cushion)));
        const float coverage = masked ? 1.0F : field_coverage(shape, width);
        const float height = record.displacement * (1.8F * dome + (0.35F + 0.65F * dome) * (2.6F * ripple + 0.75F * u.x));
        return field.built(record.tint * float4(1.0F, 1.0F, 1.0F, coverage),
            masked ? height * metal::smoothstep(0.02F, 0.92F, source.a) : height,
            field.finish.roughness + (1.0F - dome) * 0.14F,
            float4(coverage, dome, ripple, u.x));
    }
};

struct Flake_integral {
    float coverage;
    float tint;
    float relief;
    float slope_variance;
    float2 orientation;

    auto operator+(const Flake_integral other) const -> Flake_integral {
        return {coverage + other.coverage, tint + other.tint, relief + other.relief, slope_variance + other.slope_variance, orientation + other.orientation};
    }

    auto operator*(const float weight) const -> Flake_integral { return {coverage * weight, tint * weight, relief * weight, slope_variance * weight, orientation * weight}; }
};

struct Metal_flake {
    shader_metal_flake record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 size_range = 1.0F + float2(-1.0F, 1.0F) * metal::saturate(record.radius_variation);
        const float2 tilt_range = record.slope_range;
        const float2 tint_range = record.tint_range;
        const float2 radii = metal::min(0.5F / size_range.y, record.flake_radius) * size_range;
        const float aperture = planar_width(at) * metal::sqrt(M_1_PI_F) / record.pitch;
        const float expected_coverage = record.density * (M_PI_F * uniform_mean_square(radii));
        const Flake_integral average = {expected_coverage, expected_coverage * 0.5F * (tint_range.x + tint_range.y), 0.0F, 0.5F * expected_coverage * uniform_mean_square(tilt_range), float2(0.0F)};
        const auto flake = [&](const float2 id, const float2 point) -> Flake_integral {
            const float4 geometry = field.drawn(id, 11U);
            const float radius = metal::mix(radii.x, radii.y, geometry.z);
            const float2 delta = point - (0.5F + (geometry.xy - 0.5F) * metal::min(record.center_jitter, 1.0F - 2.0F * radius));
            const float2 integral = geometry.w < record.density ? disc_integral(delta, radius, aperture).xy : float2(0.0F);
            const auto shaded = [&] {
                const float4 facet = field.drawn(id, 12U);
                const float angle = math_tau * facet.x;
                const float2 facet_direction = bearing(angle);
                const float tilt = metal::mix(tilt_range.x, tilt_range.y, facet.y);
                const float tint = metal::mix(tint_range.x, tint_range.y, facet.z);
                const float resolved = radius / metal::max(radius, aperture);
                const float variance = 0.5F * tilt * tilt * (1.0F - resolved * resolved);
                return Flake_integral{integral.x, integral.x * tint, integral.y * tilt * metal::dot(delta, facet_direction), integral.x * variance, integral.x * axial_moment(facet_direction)};
            };
            return integral.x > 0.0F ? shaded() : Flake_integral{};
        };
        const Flake_integral sample = expected_coverage > 0.0F ? disc_population(at.point.xy / record.pitch, aperture, average, flake) : Flake_integral{};
        const float coverage = metal::saturate(sample.coverage);
        const float4 color = metal::mix(record.binder, record.dark, coverage) + sample.tint * (record.light - record.dark);
        const float2 roughnesses(field.finish.roughness, record.flake_roughness);
        const float2 alpha = roughnesses * roughnesses;
        const float roughness = metal::fast::sqrt(metal::fast::sqrt(metal::mix(alpha.x * alpha.x, alpha.y * alpha.y, coverage) + sample.slope_variance));
        const float relief = record.pitch * sample.relief;
        const float4 features(coverage, relief, safe_div(sample.tint, sample.coverage), sample.slope_variance);
        return field.built(color, record.embed_depth * coverage + relief, roughness, features, sample.orientation, 1.0F, coverage);
    }
};

template <Machining Direction>
struct Machined {
    shader_machined record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 point = at.point.xy - record.center;
        const float radius = metal::fast::length(point);
        constexpr bool circular = Direction == Machining::circular;
        const float fade = circular ? metal::smoothstep(0.0F, record.groove_spacing * 2.0F + planar_width(at), radius) : 1.0F;
        const float2 radial = circular ? safe_normalize(point) : rotation(record.angle)[1];
        const float2 along(radial.y, -radial.x);
        const metal::float2x2 frame(along, radial);
        const float2 p = (circular ? float2(0.0F, radius) : point * frame) / record.groove_spacing;
        const auto wave = [&](const float phase, const float2 frequency, const float amplitude) {
            const float2 gradient = frame * frequency / record.groove_spacing;
            const float2 tap = harmonic(at, phase, float3(gradient, 0.0F));
            const float slope = math_tau * amplitude * record.groove_depth;
            const float variance = 0.25F * slope * slope * metal::length_squared(gradient) * (1.0F - tap.y * tap.y);
            return float3(amplitude * tap.x, metal::abs(amplitude) * tap.y, variance);
        };
        const auto crossed = [&] {
            const float2 steps = metal::select(float2(1.0F), record.cross_frequencies, record.cross_frequencies > 0.0F);
            const float2 phase = steps * p;
            return wave(phase.y, float2(0.0F, steps.y), 0.5F) + wave(phase.x, float2(steps.x, 0.0F), -0.5F);
        };
        const auto grooved = [&] {
            const float2 scale = record.jitter_scale;
            const float span = planar_width(at) * metal::max(scale.x, scale.y) / record.groove_spacing;
            const float visible = record.jitter * detail_weight(span);
            const float4 jitter = visible > 0.0F ? visible * gradient_noise_slope(float3(p * scale, 0.0F), field.finish.seed) : float4(0.0F);
            const float2 drift = metal::select(scale * jitter.xy, float2(0.0F, scale.y * jitter.y), circular);
            return wave(p.y + jitter.w, float2(0.0F, 1.0F) + drift, 1.0F);
        };
        const float3 groove = Direction == Machining::crossed ? crossed() : grooved();
        const float roughness = variance_roughness(field.finish.roughness, groove.z);
        return field.built(record.tint, record.groove_depth * groove.x, roughness, float4(groove.x, radius, fade, groove.y), axial_moment(along), fade);
    }
};

static inline auto material_source_coverage(const device Liquid_metal& pattern, const float4 source) -> float { return pattern.record.masked != 0U ? source.a : 1.0F; }

#endif
