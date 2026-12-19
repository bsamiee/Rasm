#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/profiles.h"
#include "graphics/shading/color.h"

static inline auto box_window(const float2 steps) -> float {
    const float2 sinc = safe_div(metal::sinpi(steps), M_PI_F * steps, float2(1.0F));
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
        const float gradient = -transfer * metal::sinpi(angle);
        const float second = 0.5F * (1.0F - box_window(2.0F * steps) * metal::cospi(2.0F * angle));
        return {transfer * metal::cospi(angle), gradient, metal::max(second - gradient * gradient, 0.0F), transfer};
    }

    static auto turned(const float phase, const float2 steps) -> Wave_moments {
        const auto centered = [](const float p) { return metal::fract(p + 0.5F) - 0.5F; };
        const float x = centered(phase);
        const float2 width = metal::abs(steps);
        const float wide = metal::max(width.x, width.y);
        const float narrow = metal::min(width.x, width.y);
        const float2 reach = 0.5F * float2(wide + narrow, wide - narrow);
        const float transfer = box_window(steps);
        const auto resolved = [&] {
            const float spread = metal::dot(width, width) / 12.0F;
            return Wave_moments{8.0F * (x * x + spread) - 1.0F, 16.0F * x / math_tau, (256.0F / (math_tau * math_tau)) * spread, transfer};
        };
        const auto integrated = [&] {
            const auto primitive = [&](const float p) {
                const float t = centered(p);
                const float q = t * t;
                return float2((8.0F / 3.0F) * t * (q - 0.25F), 8.0F * q - 2.0F / 3.0F);
            };
            const auto second = [&](const float p) {
                const float t = centered(p);
                const float q = t * t;
                return float2((2.0F / 3.0F) * q * (q - 0.5F), (8.0F / 3.0F) * t * (q - 0.25F));
            };
            const float2 moments = narrow <= metal::sqrt(FLT_EPSILON) * wide ? (primitive(x + 0.5F * wide) - primitive(x - 0.5F * wide)) / wide
                                                                             : ((second(x + reach.x) - second(x + reach.y)) - (second(x - reach.y) - second(x - reach.x))) / (wide * narrow);
            const float profile = moments.x - 1.0F / 3.0F;
            const float spread = metal::max(32.0F * (profile + 1.0F) - moments.y * moments.y, 0.0F);
            return Wave_moments{profile, moments.y / math_tau, spread / (math_tau * math_tau), transfer};
        };
        return metal::abs(x) + reach.x <= 0.5F ? resolved() : integrated();
    }
};

static inline auto sine_covariance(const float2 phase, const float2 first, const float2 second, const Wave_moments a, const Wave_moments b) -> float {
    const float2 angle = 2.0F * (metal::fract(phase.x) + float2(-1.0F, 1.0F) * metal::fract(phase.y));
    const float cross_moment = 0.5F * metal::dot(metal::cospi(angle), float2(box_window(first - second), -box_window(first + second)));
    const float bound = metal::sqrt(a.variance * b.variance);
    return metal::clamp(cross_moment - a.slope * b.slope, -bound, bound);
}

struct Footprint_section {
    float2 steps;

    auto positive(const float z) const -> float3 {
        const float2 widths = metal::abs(steps);
        const float wide = metal::max(widths.x, widths.y);
        const float narrow = metal::min(widths.x, widths.y);
        const float2 reach = 0.5F * float2(wide + narrow, wide - narrow);
        const auto crossed = [&] {
            const auto integral = [](const float x) {
                const float q = x * x;
                return q * float3(0.5F, x / 6.0F, q / 12.0F);
            };
            const float2 front = metal::max(z + reach, 0.0F);
            const float2 back = metal::max(z - reach, 0.0F);
            const auto linear = [](const float x) { return x * float3(1.0F, 0.5F * x, x * x / 3.0F); };
            const float2 span = metal::max(z + 0.5F * wide * float2(1.0F, -1.0F), 0.0F);
            return narrow <= metal::sqrt(FLT_EPSILON) * wide ? (linear(span.x) - linear(span.y)) / wide
                                                             : ((integral(front.x) - integral(front.y)) - (integral(back.y) - integral(back.x))) / (wide * narrow);
        };
        const float variance = metal::dot(steps, steps) / 12.0F;
        return z >= reach.x ? float3(1.0F, z, z * z + variance) : z <= -reach.x ? float3(0.0F) : crossed();
    }
};

struct Liquid_metal {
    shader_liquid_metal record;

    auto operator()(const Material_field field, const Surface_location at, const float4 source) const -> Surface_material {
        const float2 point = at.point.xy - record.center;
        const float inradius = metal::min(record.half_extent.x, record.half_extent.y);
        const float radius = metal::clamp(record.radius, 0.0F, inradius);
        const float2 corner = metal::abs(point) - record.half_extent + radius;
        const float2 outward = metal::max(corner, 0.0F);
        const float length = metal::length(outward);
        const float2 nearest(corner.x >= corner.y, corner.y > corner.x);
        const float2 normal = metal::copysign(safe_div(outward, float2(length), nearest), point);
        const float distance = length + metal::min(metal::max(corner.x, corner.y), 0.0F) - radius;
        const bool solid = record.masked == 0U;
        const float2 cap_gradient = solid ? safe_div(-normal, float2(inradius)) : float2(0.0F);
        const float cap_position = solid ? safe_div(-distance, inradius) : metal::saturate(source.a);
        const Footprint_section footprint{at.differential(float3(cap_gradient, 0.0F))};
        const float3 inside = footprint.positive(cap_position);
        const float3 beyond = footprint.positive(cap_position - 1.0F);
        const float coverage = metal::saturate(inside.x);
        const float dome = metal::saturate(2.0F * inside.y - inside.z + beyond.z);
        const float cap_slope = 2.0F * (inside.x - inside.y + beyond.y);
        const float cap_variance = metal::max(4.0F * (inside.x - 2.0F * inside.y + inside.z - beyond.z) - cap_slope * cap_slope, 0.0F);
        const float time = field.finish.time * record.speed;
        const auto axes = rotation(math_tau * field.drawn(float2(0.0F), 0U).x);
        const float2 p = at.point.xy / record.flow_scale;
        const float visibility = detail_weight(planar_width(at) / record.flow_scale);
        const float4 current = visibility > 0.0F ? visibility * gradient_noise_slope(float3(p - axes[0] * time, time), field.finish.seed) : float4(0.0F);
        constexpr float2 frequency(1.0F, 2.0F);
        const float2 phase = frequency * (p * axes - metal::sqrt(frequency) * time) + current.w;
        const float2 a = (frequency.x * axes[0] + current.xy) / record.flow_scale;
        const float2 b = (frequency.y * axes[1] + current.xy) / record.flow_scale;
        const float2 u = at.differential(float3(a, 0.0F));
        const float2 v = at.differential(float3(b, 0.0F));
        const auto crest = Wave_moments::sampled(phase.x, u);
        const auto ripple = Wave_moments::sampled(phase.y, v);
        const float2 amplitude = 1.0F / frequency;
        const float2 share = amplitude / (amplitude.x + amplitude.y);
        const float wave = metal::dot(share, float2(crest.height, ripple.height));
        const float limit = metal::min(record.displacement, record.flow_scale / math_tau);
        const float level = record.displacement + 2.0F * dome * limit * wave;
        const float gain = dome * dome * limit;
        const float2 first = share.x * (math_tau * gain) * a;
        const float2 second = share.y * (math_tau * gain) * b;
        const float2 slope = level * cap_slope * cap_gradient + crest.slope * first + ripple.slope * second;
        const float covariance = sine_covariance(phase, u, v, crest, ripple);
        const float variance = metal::max(crest.variance * metal::length_squared(first) + ripple.variance * metal::length_squared(second) + 2.0F * covariance * metal::dot(first, second)
                                              + cap_variance * level * level * metal::length_squared(cap_gradient),
            0.0F);
        return field.built(float4(record.tint.rgb, record.tint.a * (solid ? coverage : 1.0F)),
            record.displacement * dome + gain * wave,
            variance_roughness(field.finish.roughness, 0.5F * variance),
            float4(solid ? coverage : source.a, dome, wave, current.w),
            float2(1.0F, 0.0F),
            1.0F,
            0.0F,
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
            const float offset_moment = start.y - end.y - (along + half_chord) * start.x + (along - half_chord) * end.x;
            return float3(coverage, coverage * center + offset_moment * axis);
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
        const float2 second = 0.5F * (limits * stretch - primitive);
        const float span = limits.y - limits.x;
        const float middle = 0.5F * (limits.x + limits.y);
        const float2 projected = span > metal::sqrt(FLT_EPSILON) * metal::max(stretch.x, stretch.y) ? float2(primitive.y - primitive.x, second.y - second.x) / span
                                                                                                    : float2(1.0F, middle * middle) * metal::rsqrt(1.0F + middle * middle);
        const float tint_mean = 0.5F * (record.tint_range.x + record.tint_range.y);
        const metal::float2x4 average(mean_area * float4(projected.x, projected.x * tint_mean, 0.0F, projected.y), float4(0.0F));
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
                return metal::float2x4(float4(integral.x, integral.x * tint, integral.y, integral.x * tilt * tilt), integral.x * float4(slope, axial_moment(slope)));
            };
            return geometry.w < record.density && metal::length_squared(delta) < (radius + reach) * (radius + reach) ? facet() : metal::float2x4(0.0F);
        };
        const auto sample = mean_area > 0.0F ? disc_population(at.point.xy / record.pitch, reach, average, flake) : metal::float2x4(0.0F);
        const float4 material = sample[0];
        const float coverage = metal::saturate(material.x);
        const float tint = safe_div(material.y, material.x);
        const float relief = record.pitch * material.z;
        const float2 slope = safe_div(sample[1].xy, float2(material.x));
        const float mean_square = metal::length_squared(slope);
        const float second_moment = safe_div(material.w, material.x);
        const float variance = metal::max(second_moment - mean_square, 0.0F);
        const float2 axial = safe_div(sample[1].zw, float2(material.x)) - axial_moment(slope);
        const float2 orientation = -safe_div(axial, float2(metal::max(variance, metal::length(axial))));
        const float4 particle = premultiply(metal::mix(record.dark, record.light, tint), coverage);
        const float4 associated = premultiply(record.binder, 1.0F - coverage) + particle;
        const float exposure = safe_div(particle.a, associated.a);
        const float mixed_variance = 0.5F * exposure * metal::max(second_moment - exposure * mean_square, 0.0F);
        const float roughness = phase_roughness(field.finish.roughness, record.flake_roughness, exposure, mixed_variance);
        return field.built(unpremultiply(associated),
            record.embed_depth * coverage + relief,
            roughness,
            float4(coverage, relief, tint, 0.5F * coverage * variance),
            orientation,
            1.0F,
            exposure,
            1.0F,
            float4(slope, 0.0F, 0.0F));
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
        const auto tool_jitter = [&](const metal::float2x2 axes, const uint seed) {
            const float2 scale = record.jitter_scale / pitch;
            const Surface_location marks{float3((point * axes) * scale, 0.0F), float3((at.dx.xy * axes) * scale, 0.0F), float3((at.dy.xy * axes) * scale, 0.0F)};
            const float visible = record.jitter * detail_weight(marks.footprint());
            const float4 wander = visible > 0.0F ? visible * gradient_noise_slope(marks.point, seed) : float4(0.0F);
            return float3(axes * (wander.xy * scale), wander.w);
        };
        const float2 frequency = crossed ? metal::select(float2(1.0F), record.cross_frequencies, record.cross_frequencies > 0.0F) : float2(0.0F, 1.0F);
        const float3 first_jitter = tool_jitter(frame, field.finish.seed);
        const float3 second_jitter = crossed ? tool_jitter(rotation(frame[1]), branch(field.finish.seed, 1U)) : float3(0.0F);
        const float2 radial = safe_div(point, float2(radius));
        const float2 phase = frequency * (float2(p.x, circular ? radius / pitch : p.y) + float2(second_jitter.z, first_jitter.z)) + float2(0.5F, circular ? 0.0F : 0.5F);
        const float2 a = frequency.y * ((circular ? radial : frame[1]) / pitch + first_jitter.xy);
        const float2 b = frequency.x * (frame[0] / pitch + second_jitter.xy);
        const float2 u = at.differential(float3(a, 0.0F));
        const float2 v = at.differential(float3(b, 0.0F));
        const auto first = circular ? Wave_moments::turned(phase.y, u) : Wave_moments::sampled(phase.y, u);
        const auto second = crossed ? Wave_moments::sampled(phase.x, v) : Wave_moments{};
        const float covariance = crossed ? sine_covariance(phase.yx, u, v, first, second) : 0.0F;
        const float2 power(metal::length_squared(a), metal::length_squared(b));
        const float2 unresolved(first.variance, second.variance);
        const float shared = 2.0F * covariance * metal::dot(a, b);
        const float variance = metal::max(metal::dot(unresolved, power) + shared, 0.0F);
        const float2 response(first.response, second.response);
        const float2 energy = unresolved + 0.5F * response * response;
        const float2 axis = energy.x * axial_moment(a) + energy.y * axial_moment(b) + 2.0F * covariance * float2(a.x * b.x - a.y * b.y, a.x * b.y + a.y * b.x);
        const float2 direction = -safe_div(axis, float2(metal::max(metal::dot(energy, power) + shared, metal::length(axis))));
        const float runout = circular ? metal::max(pitch, planar_width(at)) : pitch;
        const float r = metal::saturate(radius / runout);
        const float fade = circular ? r * r * (3.0F - 2.0F * r) : 1.0F;
        const float2 taper = circular ? (6.0F * r * (1.0F - r) / runout) * radial : float2(0.0F);
        const float pass_weight = crossed ? 0.5F : 1.0F;
        const float height = fade * pass_weight * (first.height + second.height);
        const float depth = record.groove_depth * pass_weight;
        const float scale = math_tau * depth * fade;
        const float roughness = variance_roughness(field.finish.roughness, 0.5F * variance * scale * scale);
        const float2 slope = scale * (first.slope * a + second.slope * b) + (depth * first.height) * taper;
        return field.built(
            record.tint, record.groove_depth * height, roughness, float4(height, radius, fade, pass_weight * (response.x + response.y)), direction, fade, 0.0F, 1.0F, float4(slope, 0.0F, 1.0F));
    }
};

template <Machining Direction>
static inline auto analytic_height(const Machined<Direction>) -> bool {
    return true;
}

#endif
