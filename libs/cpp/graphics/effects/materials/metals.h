#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/profiles.h"
#include "graphics/shading/color.h"

static inline auto box_window(const float2 steps) -> float {
    const float2 sinc = safe_div(metal::sinpi(steps), M_PI_F * steps, float2(1.0F));
    return sinc.x * sinc.y;
}

struct Footprint_section {
    float2 steps;

    auto positive(const float z) const -> float3 {
        const float2 widths = metal::abs(steps);
        const float wide = metal::max(widths.x, widths.y);
        const float narrow = metal::min(widths.x, widths.y);
        const float reach = 0.5F * (wide + narrow);
        const float edge = metal::abs(z);
        const float cap = metal::max(reach - edge, 0.0F);
        const float strip = metal::max(0.5F * wide - edge, 0.0F);
        const float variance = narrow * narrow / 12.0F;
        const float3 full(1.0F, z, z * z + wide * wide / 12.0F + variance);
        const float3 tail = cap < narrow ? (0.5F * (cap / wide) * (cap / narrow)) * float3(1.0F, cap / 3.0F, cap * cap / 6.0F)
                                         : safe_div(float3(strip, 0.5F * (strip * strip + variance), strip * (strip * strip / 3.0F + variance)), float3(wide));
        const float3 bound = metal::select(tail, float3(0.0F), bool3(edge >= reach));
        return z >= 0.0F ? full + float3(-1.0F, 1.0F, -1.0F) * bound : bound;
    }
};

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
        const float x = metal::fract(metal::fract(phase) + 0.5F) - 0.5F;
        const float2 width = metal::abs(steps);
        const float wide = metal::max(width.x, width.y);
        const float narrow = metal::min(width.x, width.y);
        const float2 reach = 0.5F * float2(wide + narrow, wide - narrow);
        const auto sampled = [&] {
            const float spread = metal::dot(width, width) / 12.0F;
            const float edge = metal::abs(x) - 0.5F;
            const Footprint_section section{steps};
            const float3 spill = edge + reach.x > 0.0F ? section.positive(edge) : float3(0.0F);
            const float mean_slope = 16.0F * metal::copysign(1.0F, x) * (metal::abs(x) - spill.x);
            const float slope_variance = 256.0F * (spread + spill.x * (1.0F - spill.x + 2.0F * edge) - 2.0F * spill.y);
            return float3(8.0F * (x * x + spread - 2.0F * spill.y) - 1.0F, mean_slope, slope_variance);
        };
        const auto integrated = [&] {
            const auto strip = [&] {
                const float2 t = metal::fract(x + 0.5F + 0.5F * float2(wide, -wide)) - 0.5F;
                const float2 q = t * t;
                const float2 h = (8.0F / 3.0F) * t * (q - 0.25F);
                return float2(h.x - h.y, 8.0F * (q.x - q.y)) / wide;
            };
            const auto area = [&] {
                const float4 t = metal::fract(x + 0.5F + float4(reach, -reach.yx)) - 0.5F;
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

static inline auto slope_moment(const float2 slope) -> float3 { return float3(metal::length_squared(slope), axial_moment(slope)); }

static inline auto slope_moment(const metal::float2x2 basis, const float2 variance, const float covariance) -> float3 {
    const float2 a = basis[0];
    const float2 b = basis[1];
    const float3 mixed(metal::dot(a, b), a.x * b.x - a.y * b.y, a.x * b.y + a.y * b.x);
    return variance.x * slope_moment(a) + variance.y * slope_moment(b) + 2.0F * covariance * mixed;
}

template <typename Sample>
static inline auto split_footprint(const Surface_location at, const float weight, const Sample sample) {
    const auto refined = [&] {
        const float3 dx = 0.5F * at.dx;
        const float3 dy = 0.5F * at.dy;
        const auto tap = [&](const float3 offset) { return sample({at.point + 0.5F * offset, dx, dy}); };
        const auto split = 0.25F * (tap(dx + dy) + tap(dx - dy) + tap(dy - dx) + tap(-dx - dy));
        return weight >= 1.0F ? split : sample(at) * (1.0F - weight) + split * weight;
    };
    return weight > 0.0F ? refined() : sample(at);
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
            const Footprint_section footprint{site.differential(float3(cap_gradient, 0.0F))};
            const float3 inside = footprint.positive(cap_position);
            const float3 beyond = footprint.positive(cap_position - 1.0F);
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
            1.0F,
            float4(slope, 0.0F, float(solid)));
    }
};

static inline auto material_source_coverage(const device Liquid_metal& pattern, const float4 source) -> float { return pattern.record.masked != 0U ? source.a : 1.0F; }

static inline auto analytic_height(const Liquid_metal pattern) -> bool { return pattern.record.masked == 0U; }

struct Flake_footprint {
    float2 dx;
    float2 dy;

    auto operator()(const float2 offset, const float radius, const float2 slope) const -> float2 {
        const float stretch = metal::sqrt(1.0F + metal::length_squared(slope));
        const auto lift = [&](const float2 p) { return p + slope * (metal::dot(slope, p) / (1.0F + stretch)); };
        const float2 center = lift(offset);
        const float2 x = lift(dx);
        const float2 second = lift(dy);
        const float2 y = metal::copysign(1.0F, wedge(x, second)) * second;
        const float2 right = 0.5F * (x + y);
        const float2 left = 0.5F * (y - x);
        const float area = wedge(x, y);
        const float square = radius * radius;
        const float reach = metal::max(metal::length_squared(right), metal::length_squared(left));
        const float2 sides(metal::length_squared(x), metal::length_squared(y));
        const float2 distances(wedge(x, center), wedge(center, y));
        const bool contained = area > 0.0F && metal::all(metal::abs(distances) + radius * metal::sqrt(sides) <= 0.5F * area);
        const float furthest = metal::length_squared(center)
                               + metal::max(metal::length_squared(right) + 2.0F * metal::abs(metal::dot(center, right)), metal::length_squared(left) + 2.0F * metal::abs(metal::dot(center, left)));
        const auto band = [&] {
            const float2 axis = safe_normalize(sides.x >= sides.y ? x : y);
            const float2 steps(metal::dot(x, axis), metal::dot(y, axis));
            const float across = wedge(center, axis);
            const float along = metal::dot(center, axis);
            const float half_chord = metal::sqrt(metal::max(square - across * across, 0.0F));
            const Footprint_section section{steps};
            const float3 start = section.positive(along + half_chord);
            const float3 end = section.positive(along - half_chord);
            const float coverage = metal::saturate(start.x - end.x);
            const float axial = start.y - end.y - half_chord * (start.x + end.x);
            return float3(coverage, (coverage * across) * float2(axis.y, -axis.x) + axial * axis);
        };
        const auto clipped = [&] {
            const auto arc = [&](const float2 a, const float2 b) {
                const float angle = metal::precise::atan2(wedge(a, b), metal::dot(a, b));
                const float2 direction = safe_normalize(b) - safe_normalize(a);
                return square * float3(0.5F * angle, (radius / 3.0F) * float2(direction.y, -direction.x));
            };
            const auto edge = [&](const float2 a, const float2 b) {
                const float2 step = b - a;
                const float inverse = metal::rsqrt(metal::length_squared(step));
                const float distance = wedge(a, step) * inverse;
                const float chord = metal::sqrt(metal::max(square - distance * distance, 0.0F));
                const float2 t = metal::saturate(inverse * (float2(-chord, chord) - metal::dot(a, step) * inverse));
                const auto crossed = [&] {
                    const float2 start = metal::mix(a, b, t.x);
                    const float2 end = metal::mix(a, b, t.y);
                    const float3 middle = (0.5F * wedge(start, end)) * float3(1.0F, (start + end) / 3.0F);
                    return middle + (t.x > 0.0F ? arc(a, start) : float3(0.0F)) + (t.y < 1.0F ? arc(end, b) : float3(0.0F));
                };
                return t.x < t.y ? crossed() : arc(a, b);
            };
            const float2 a = center - right;
            const float2 b = center - left;
            const float2 c = center + right;
            const float2 d = center + left;
            return (edge(a, b) + edge(b, c) + edge(c, d) + edge(d, a)) / area;
        };
        const auto boundary = [&] {
            const auto tangent = [&] {
                const float distance = metal::length(center);
                const float2 normal = safe_div(center, float2(distance));
                const float coverage = footprint_half_plane(distance - radius, float2(metal::dot(normal, x), metal::dot(normal, y)));
                return float3(coverage, coverage * center);
            };
            return reach <= metal::sqrt(FLT_EPSILON) * square ? tangent() : area <= metal::sqrt(FLT_EPSILON) * reach ? band() : clipped();
        };
        const float3 moments = furthest <= square ? float3(1.0F, center) : contained ? float3(M_PI_F * square / area, 0.0F, 0.0F) : boundary();
        return float2(metal::saturate(moments.x), metal::dot(moments.yz, slope) / stretch);
    }
};

struct Metal_flake {
    shader_metal_flake record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const Flake_footprint footprint{at.dx.xy / record.pitch, at.dy.xy / record.pitch};
        const float reach = 0.5F * metal::max(metal::length(footprint.dx + footprint.dy), metal::length(footprint.dx - footprint.dy));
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
                const float tilt = metal::mix(record.slope_range.x, record.slope_range.y, draw.y);
                const float2 slope = tilt * bearing(math_tau * draw.x);
                const float tint = metal::mix(record.tint_range.x, record.tint_range.y, draw.z);
                const float2 integral = footprint(delta, radius, slope);
                const float visible = integral.x * metal::mix(alpha.x, alpha.y, tint);
                return metal::float2x4(float4(integral.x, integral.x * tint, integral.y, visible * tilt * tilt), visible * float4(slope, axial_moment(slope)));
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
            1.0F,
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
            const float fade = circular ? center * center * (3.0F - 2.0F * center) : 1.0F;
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
        const float reach = 0.5F * metal::max(metal::length(at.dx.xy + at.dy.xy), metal::length(at.dx.xy - at.dy.xy));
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
            1.0F,
            float4(depth * relief.yz, 0.0F, 1.0F));
    }
};

template <Machining Direction>
static inline auto analytic_height(const Machined<Direction>) -> bool {
    return true;
}

#endif
