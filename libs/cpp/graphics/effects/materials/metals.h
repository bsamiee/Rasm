#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/profiles.h"
#include "graphics/shading/color.h"

static inline auto tent_window(const float2 steps) -> float {
    const float2 sinc = safe_div(metal::sinpi(steps), M_PI_F * steps, float2(1.0F));
    const float response = sinc.x * sinc.y;
    return response * response;
}

struct Wave_moments {
    float height;
    float slope;
    float variance;
    float response;

    static auto sampled(const float phase, const float2 steps) -> Wave_moments {
        const float response = tent_window(steps);
        const float sine = metal::sinpi(2.0F * phase);
        const float octave = tent_window(2.0F * steps);
        const float variance = 0.5F * (1.0F - octave) + (octave - response * response) * sine * sine;
        return {response * metal::cospi(2.0F * phase), response * sine, metal::max(variance, 0.0F), response};
    }
};

struct Liquid_metal {
    shader_liquid_metal record;

    auto operator()(const Material_field field, const Surface_location at, const float4 source) const -> Surface_material {
        constexpr float capillary_frequency = 2.0F;
        const bool masked = record.masked != 0U;
        const float2 point = at.point.xy - record.center;
        const float inradius = metal::min(record.half_extent.x, record.half_extent.y);
        const float radius = metal::clamp(record.radius, 0.0F, inradius);
        const float2 corner = metal::abs(point) - record.half_extent + radius;
        const float2 outward = metal::max(corner, 0.0F);
        const bool x_edge = corner.x >= corner.y;
        const float2 normal = metal::copysign(metal::any(outward > 0.0F) ? safe_normalize(outward) : float2(x_edge, !x_edge), point);
        const float distance = rounded_box(point, record.half_extent, radius);
        const float coverage = masked ? 1.0F : footprint_half_plane(distance, at.differential(float3(normal, 0.0F)));
        const float cushion = metal::saturate(masked ? source.a : safe_div(-distance, inradius));
        const float dome = cushion * (2.0F - cushion);
        const float phase = field.finish.time * record.speed;
        const float2 heading = bearing(math_tau * field.drawn(float2(0.0F), 0U).x);
        const float2 p = at.point.xy / record.flow_scale;
        const float visibility = detail_weight(planar_width(at) / record.flow_scale);
        const float4 current = visibility > 0.0F ? visibility * gradient_noise_slope(float3(p - heading * phase, phase), field.finish.seed) : float4(0.0F);
        const float2 wavevector = capillary_frequency * heading + current.xy;
        const float travel = capillary_frequency * metal::sqrt(capillary_frequency) * phase;
        const auto ripple = Wave_moments::sampled(capillary_frequency * metal::dot(p, heading) + current.w - travel, at.differential(float3(wavevector / record.flow_scale, 0.0F)));
        const float depth = record.displacement * dome;
        const float steepness = 0.25F * math_tau * depth / record.flow_scale;
        const float variance = 0.5F * steepness * steepness * ripple.variance * metal::length_squared(wavevector);
        return field.built(record.tint * float4(1.0F, 1.0F, 1.0F, coverage),
            depth * (1.0F + 0.5F * current.w + 0.25F * ripple.height),
            variance_roughness(field.finish.roughness, variance),
            float4(masked ? source.a : coverage, dome, ripple.height, current.w));
    }
};

static inline auto material_source_coverage(const device Liquid_metal& pattern, const float4 source) -> float { return pattern.record.masked != 0U ? source.a : 1.0F; }

struct Metal_flake {
    shader_metal_flake record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 dx = at.dx.xy;
        const float2 dy = at.dy.xy;
        const float major = planar_width(at);
        const float2 half_span = (0.5F / record.pitch) * float2(major, safe_div(metal::abs(wedge(dx, dy)), major));
        const float reach = metal::length(half_span);
        const float2 axial = axial_moment(dx) + axial_moment(dy);
        const float2 heading = metal::any(axial != 0.0F) ? axial : axial_moment(dx);
        const auto axes = rotation(0.5F * metal::precise::atan2(heading.y, heading.x));
        const auto overlap = [&](const float2 delta, const float radius) {
            const float2 p = delta * axes;
            const auto strips = [&] {
                constexpr float3 weights = float3(5.0F, 8.0F, 5.0F) / 18.0F;
                const auto chord_at = [&](const auto y) { return metal::sqrt(metal::max((radius - y) * (radius + y), 0.0F)); };
                const float limit = chord_at(metal::max(metal::abs(p.x) - half_span.x, 0.0F));
                const float2 clipped = metal::clamp(float2(-limit, limit) - p.y, -half_span.y, half_span.y);
                const float span = clipped.y - clipped.x;
                const float3 y = p.y + 0.5F * (clipped.x + clipped.y + (metal::sqrt(3.0F / 5.0F) * span) * float3(-1.0F, 0.0F, 1.0F));
                const float3 chord = chord_at(y);
                const float3 low = metal::clamp(-chord - p.x, -half_span.x, half_span.x);
                const float3 high = metal::clamp(chord - p.x, -half_span.x, half_span.x);
                const float share = safe_div(span, 2.0F * half_span.y, float(metal::abs(p.y) < limit));
                const float3 area = (share / (2.0F * half_span.x)) * weights * (high - low);
                return float3(metal::dot(area, float3(1.0F)), axes * float2(metal::dot(area, p.x + 0.5F * (low + high)), metal::dot(area, y)));
            };
            const bool covered = metal::length_squared(metal::abs(p) + half_span) <= radius * radius;
            const bool enclosed = metal::all(metal::abs(p) + radius <= half_span);
            return covered || enclosed ? metal::select(float3(safe_div(M_PI_F * radius * radius, 4.0F * half_span.x * half_span.y), 0.0F, 0.0F), float3(1.0F, delta), covered) : strips();
        };

        const float2 size = 1.0F + float2(-1.0F, 1.0F) * metal::saturate(record.radius_variation);
        const float2 radii = metal::min(0.5F / size.y, record.flake_radius) * size;
        const float mean_area = record.density * M_PI_F * uniform_mean_square(radii);
        const float expected_tint = 0.5F * (record.tint_range.x + record.tint_range.y);
        const metal::float2x4 average(mean_area * float4(1.0F, expected_tint, 0.0F, uniform_mean_square(record.slope_range)), float4(0.0F));
        const auto flake = [&](const float2 id, const float2 point) {
            const float4 geometry = field.drawn(id, 11U);
            const float radius = metal::mix(radii.x, radii.y, geometry.z);
            const float2 center = 0.5F + (geometry.xy - 0.5F) * metal::min(record.center_jitter, 1.0F - 2.0F * radius);
            const float2 delta = point - center;
            const float3 integral = geometry.w < record.density && metal::length_squared(delta) < (radius + reach) * (radius + reach) ? overlap(delta, radius) : float3(0.0F);
            const auto facet = [&] {
                const float4 draw = field.drawn(id, 12U);
                const float2 axis = bearing(math_tau * draw.x);
                const float tilt = metal::mix(record.slope_range.x, record.slope_range.y, draw.y);
                const float tint = metal::mix(record.tint_range.x, record.tint_range.y, draw.z);
                return metal::float2x4(float4(integral.x, integral.x * tint, tilt * metal::dot(integral.yz, axis), integral.x * tilt * tilt), integral.x * float4(tilt * axis, axial_moment(axis)));
            };
            return integral.x > 0.0F ? facet() : metal::float2x4(0.0F);
        };
        const auto sample = mean_area > 0.0F ? disc_population(at.point.xy / record.pitch, reach, average, flake) : metal::float2x4(0.0F);
        const float4 material = sample[0];
        const float coverage = metal::saturate(material.x);
        const float tint = safe_div(material.y, material.x);
        const float relief = record.pitch * material.z;
        const float squared_slope = metal::length_squared(sample[1].xy);
        const float variance = 0.5F * metal::max(material.w - safe_div(squared_slope, material.x), 0.0F);
        const float4 particle = premultiply(metal::mix(record.dark, record.light, tint), coverage);
        const float4 associated = premultiply(record.binder, 1.0F - coverage) + particle;
        const float exposure = safe_div(particle.a, associated.a);
        const float conditional_second = safe_div(material.w, material.x);
        const float conditional_mean_square = safe_div(squared_slope, material.x * material.x);
        const float mixed_variance = 0.5F * exposure * metal::max(conditional_second - exposure * conditional_mean_square, 0.0F);
        const float roughness = phase_roughness(field.finish.roughness, record.flake_roughness, exposure, mixed_variance);
        return field.built(unpremultiply(associated), record.embed_depth * coverage + relief, roughness, float4(coverage, relief, tint, variance), sample[1].zw, 1.0F, exposure);
    }
};

enum class Machining : uint { linear, circular, crossed };

template <Machining Direction>
struct Machined {
    shader_machined record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        constexpr bool circular = Direction == Machining::circular;
        constexpr bool crossed = Direction == Machining::crossed;
        const float2 point = at.point.xy - record.center;
        const float radius = metal::fast::length(point);
        const auto frame = rotation(record.angle);
        const float pitch = record.groove_spacing;
        const float2 p = (point * frame) / pitch;
        const float2 scale = record.jitter_scale;
        const Surface_location marks{float3(p * scale, 0.0F), float3(((at.dx.xy * frame) / pitch) * scale, 0.0F), float3(((at.dy.xy * frame) / pitch) * scale, 0.0F)};
        const float visible = record.jitter * detail_weight(marks.footprint());
        const float4 jitter = visible > 0.0F ? visible * gradient_noise_slope(marks.point, field.finish.seed) : float4(0.0F);
        const float2 drift = frame * (jitter.xy * scale);
        const float2 frequency = crossed ? metal::select(float2(1.0F), record.cross_frequencies, record.cross_frequencies > 0.0F) : float2(0.0F, 1.0F);
        const float2 phase = frequency * (float2(p.x, circular ? radius / pitch : p.y) + jitter.w) + float2(0.5F, 0.0F);
        const float2 a = frequency.y * ((circular ? safe_normalize(point) : frame[1]) + drift) / pitch;
        const float2 b = frequency.x * (frame[0] + drift) / pitch;
        const float2 u = at.differential(float3(a, 0.0F));
        const float2 v = at.differential(float3(b, 0.0F));
        const auto first = Wave_moments::sampled(phase.y, u);
        const auto second = crossed ? Wave_moments::sampled(phase.x, v) : Wave_moments{};
        const auto correlation = [&] {
            const float2 angles = 2.0F * (phase.y + float2(-phase.x, phase.x));
            const float2 windows(tent_window(u - v), tent_window(u + v));
            const float product = 0.5F * metal::dot(float2(1.0F, -1.0F) * metal::cospi(angles), windows);
            const float bound = metal::sqrt(first.variance * second.variance);
            return metal::clamp(product - first.slope * second.slope, -bound, bound);
        };
        const float covariance = crossed ? correlation() : 0.0F;
        const float2 power(metal::length_squared(a), metal::length_squared(b));
        const float2 unresolved(first.variance, second.variance);
        const float shared = 2.0F * covariance * metal::dot(a, b);
        const float variance = metal::max(metal::dot(unresolved, power) + shared, 0.0F);
        const float2 response(first.response, second.response);
        const float2 energy = unresolved + 0.5F * response * response;
        const float2 axis = energy.x * axial_moment(a) + energy.y * axial_moment(b) + 2.0F * covariance * float2(a.x * b.x - a.y * b.y, a.x * b.y + a.y * b.x);
        const float2 direction = -safe_div(axis, float2(metal::max(metal::dot(energy, power) + shared, metal::length(axis))));
        const float fade = circular ? metal::smoothstep(0.0F, metal::max(pitch, planar_width(at)), radius) : 1.0F;
        const float pass_weight = crossed ? 0.5F : 1.0F;
        const float height = fade * pass_weight * (first.height + second.height);
        const float slope = math_tau * record.groove_depth * fade * pass_weight;
        const float roughness = variance_roughness(field.finish.roughness, 0.5F * variance * slope * slope);
        return field.built(record.tint, record.groove_depth * height, roughness, float4(height, radius, fade, pass_weight * (response.x + response.y)), direction, fade);
    }
};

#endif
