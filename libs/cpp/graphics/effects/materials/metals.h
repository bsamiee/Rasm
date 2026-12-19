#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/profiles.h"
#include "graphics/shading/color.h"

static inline auto box_window(const float2 steps) -> float {
    const float2 sinc = box_sinc(steps);
    return sinc.x * sinc.y;
}

struct Wave_moments {
    float height;
    float slope;
    float variance;
    float response;

    static auto sampled(const float phase, const float2 steps) -> Wave_moments {
        const float angle = 2.0F * metal::fract(phase);
        const float transfer = box_window(steps);
        const float sine = metal::sinpi(angle);
        const float second = box_window(2.0F * steps);
        const float variance = metal::fma(second - transfer * transfer, sine * sine, 0.5F * (1.0F - second));
        return {transfer * metal::cospi(angle), -transfer * sine, metal::max(variance, 0.0F), transfer};
    }

    static auto turned(const float phase, const float2 steps) -> Wave_moments {
        const auto wrapped = [](const auto turns) { return turns - metal::rint(turns); };
        const float x = wrapped(phase);
        const float2 width = metal::abs(steps);
        const float wide = metal::max(width.x, width.y);
        const float narrow = metal::min(width.x, width.y);
        const float2 reach = 0.5F * float2(wide + narrow, wide - narrow);
        const auto sampled = [&] {
            const float spread = metal::dot(width, width) / 12.0F;
            const float edge = metal::abs(x) - 0.5F;
            const float3 spill = box_positive(edge, steps);
            const float mean_slope = 16.0F * metal::copysign(1.0F, x) * (metal::abs(x) - spill.x);
            const float slope_variance = 256.0F * (spread + spill.x * (1.0F - spill.x + 2.0F * edge) - 2.0F * spill.y);
            return float3(8.0F * (x * x + spread - 2.0F * spill.y) - 1.0F, mean_slope, slope_variance);
        };
        const auto integrated = [&] {
            const auto strip = [&] {
                const float2 t = wrapped(x + 0.5F * float2(wide, -wide));
                const float2 q = t * t;
                const float2 h = (8.0F / 3.0F) * t * (q - 0.25F);
                return float2(h.x - h.y, 8.0F * (q.x - q.y)) / wide;
            };
            const auto area = [&] {
                const float4 t = wrapped(x + float4(reach, -reach.yx));
                const float4 q = t * t;
                const float4 signs(1.0F, -1.0F, -1.0F, 1.0F);
                return float2((2.0F / 3.0F) * metal::dot(signs, q * (q - 0.5F)), (8.0F / 3.0F) * metal::dot(signs, t * (q - 0.25F))) / (wide * narrow);
            };
            const float2 profile = (narrow <= metal::sqrt(FLT_EPSILON) * wide ? strip() : area()) - float2(1.0F / 3.0F, 0.0F);
            return float3(profile, 32.0F * (profile.x + 1.0F) - profile.y * profile.y);
        };
        const float3 profile = reach.x <= 0.5F ? sampled() : integrated();
        return {metal::clamp(profile.x, -1.0F, 1.0F), profile.y / math_tau, metal::max(profile.z, 0.0F) / (math_tau * math_tau), box_window(steps)};
    }
};

static inline auto sine_covariance(const float2 phase, const float2 first, const float2 second, const Wave_moments a, const Wave_moments b) -> float {
    const float2 angle = 2.0F * (metal::fract(phase.x) + float2(-1.0F, 1.0F) * metal::fract(phase.y));
    const float cross_moment = 0.5F * metal::dot(metal::cospi(angle), float2(box_window(first - second), -box_window(first + second)));
    const float bound = metal::sqrt(a.variance * b.variance);
    return metal::clamp(cross_moment - a.slope * b.slope, -bound, bound);
}

static inline auto slope_moment(const float2 a, const float2 b) -> float3 { return float3(metal::dot(a, b), a.x * b.x - a.y * b.y, a.x * b.y + a.y * b.x); }

static inline auto slope_moment(const metal::float2x2 basis, const float2 variance, const float covariance) -> float3 {
    return variance.x * slope_moment(basis[0], basis[0]) + variance.y * slope_moment(basis[1], basis[1]) + 2.0F * covariance * slope_moment(basis[0], basis[1]);
}

template <typename Sample>
static inline auto split_footprint(const Surface_location at, const float weight, const Sample sample) {
    const auto split = [&] {
        const float3 dx = 0.5F * at.dx;
        const float3 dy = 0.5F * at.dy;
        const auto tap = [&](const float3 offset) { return sample({at.point + 0.5F * offset, dx, dy}); };
        return 0.25F * (tap(dx + dy) + tap(dx - dy) + tap(dy - dx) + tap(-dx - dy));
    };
    return crossfade(weight, split, [&] { return sample(at); });
}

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
                const float2 phase = frequency * (p * axes - metal::sqrt(frequency) * time) + current.w;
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
            float4(slope, 0.0F, float(solid)));
    }
};

static inline auto material_source_coverage(const device Liquid_metal& pattern, const float4 source) -> float { return pattern.record.masked != 0U ? source.a : 1.0F; }

static inline auto analytic_height(const Liquid_metal pattern) -> bool { return pattern.record.masked == 0U; }

struct Metal_flake {
    shader_metal_flake record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float reach = planar_reach(at) / record.pitch;
        const float2 size = 1.0F + float2(-1.0F, 1.0F) * metal::saturate(record.radius_variation);
        const float2 radii = metal::min(0.5F / size.y, record.flake_radius) * size;
        const float mean_area = record.density * M_PI_F * uniform_mean_square(radii);
        const float2 limits = record.slope_range;
        const float2 stretch = metal::sqrt(1.0F + limits * limits);
        const float2 primitive = metal::asinh(limits);
        const float2 square = limits * limits;
        const float2 small = limits * square * (1.0F / 3.0F + square * (-1.0F / 10.0F + square * (3.0F / 56.0F - square * (5.0F / 144.0F))));
        const float2 second = metal::select(0.5F * (limits * stretch - primitive), small, metal::abs(limits) < 0.25F);
        const float span = limits.y - limits.x;
        const float middle = 0.5F * (limits.x + limits.y);
        const float2 projected = span > metal::sqrt(FLT_EPSILON) * metal::max(stretch.x, stretch.y) ? float2(primitive.y - primitive.x, second.y - second.x) / span
                                                                                                    : float2(1.0F, middle * middle) * metal::rsqrt(1.0F + middle * middle);
        const float tint_mean = 0.5F * (record.tint_range.x + record.tint_range.y);
        const float2 alpha(record.dark.a, record.light.a);
        const metal::float2x4 average(mean_area * float4(projected.x, projected.x * tint_mean, 0.0F, projected.y * metal::mix(alpha.x, alpha.y, tint_mean)), float4(0.0F));
        const auto flake = [&](const float2 id, const float2 point) {
            const float4 geometry = field.drawn(id, 11U);
            const float radius = metal::mix(radii.x, radii.y, geometry.z);
            const float2 center = 0.5F + (geometry.xy - 0.5F) * metal::min(record.center_jitter, 1.0F - 2.0F * radius);
            const float2 delta = point - center;
            const auto facet = [&] {
                const float4 draw = field.drawn(id, 12U);
                const float tilt = metal::mix(limits.x, limits.y, draw.y);
                const float2 slope = tilt * bearing(math_tau * draw.x);
                const float tint = metal::mix(record.tint_range.x, record.tint_range.y, draw.z);
                const float secant = metal::sqrt(1.0F + tilt * tilt);
                const auto lift = [&](const float2 p) { return p + slope * (metal::dot(slope, p) / (1.0F + secant)); };
                const auto disc = disc_moments(lift(delta), lift(at.dx.xy / record.pitch), lift(at.dy.xy / record.pitch), radius);
                const float visible = disc.area * metal::mix(alpha.x, alpha.y, tint);
                return metal::float2x4(float4(disc.area, disc.area * tint, metal::dot(disc.first, slope) / secant, visible * tilt * tilt), visible * float4(slope, axial_moment(slope)));
            };
            return geometry.w < record.density && metal::length_squared(delta) < (radius + reach) * (radius + reach) ? facet() : metal::float2x4(0.0F);
        };
        const auto sample = mean_area > 0.0F ? disc_population(at.point.xy / record.pitch, reach, average, flake) : metal::float2x4(0.0F);
        const float4 material = sample[0];
        const float coverage = metal::saturate(material.x);
        const float tint = safe_div(material.y, material.x);
        const float relief = record.pitch * material.z;
        const float4 particle = coverage * metal::mix(premultiply(record.dark), premultiply(record.light), tint);
        const float4 associated = premultiply(record.binder, 1.0F - coverage) + particle;
        const float4 conditional = safe_div(sample[1], float4(particle.a));
        const float2 slope = conditional.xy;
        const float mean_square = metal::length_squared(slope);
        const float second_moment = safe_div(material.w, particle.a);
        const float variance = metal::max(second_moment - mean_square, 0.0F);
        const float2 axial = conditional.zw - axial_moment(slope);
        const float2 orientation = safe_div(axial, float2(metal::max(variance, metal::length(axial))));
        const float exposure = safe_div(particle.a, associated.a);
        const float mixed_variance = 0.5F * exposure * metal::max(second_moment - exposure * mean_square, 0.0F);
        const float roughness = phase_roughness(field.finish.roughness, record.flake_roughness, exposure, mixed_variance);
        auto surface = field.built(unpremultiply(associated),
            record.embed_depth * coverage + relief,
            roughness,
            float4(coverage, relief, tint, 0.5F * coverage * variance),
            orientation,
            1.0F,
            0.0F,
            float4(slope, 0.0F, 0.0F));
        surface.metalness = exposure;
        return surface;
    }
};

enum class Machining : uint { linear, circular, crossed };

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
                const float visible = record.jitter * detail_weight(marks.footprint());
                const float4 wander = visible > 0.0F ? visible * gradient_noise_slope(marks.point, seed) : float4(0.0F);
                const float phase = cycles * (distance / pitch + wander.w);
                return float3(cycles * (direction / pitch + axes * (wander.xy * scale)), phase);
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
            const float2 response(first.response, second.response);
            const float3 mixed = slope_moment(basis, variance, covariance);
            const float3 grain = mixed + slope_moment(basis, 0.5F * response * response, 0.0F);
            return metal::float2x4(float4(height, slope, mixed.x + metal::length_squared(slope)), float4(grain, response.x + response.y));
        };
        const float radius = metal::length(at.point.xy - record.center);
        const float reach = planar_reach(at);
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
            float4(depth * relief.yz, 0.0F, 1.0F));
    }
};

template <Machining Direction>
static inline auto analytic_height(const Machined<Direction>) -> bool {
    return true;
}

#endif
