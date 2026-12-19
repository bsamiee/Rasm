#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/profiles.h"

static inline auto planar_noise_slope(const float2 point, const uint seed) -> float3 {
    return gradient_sum(Noise_point(point), seed, float3(0.0F), [](const float weight, const float signal, const float3 gradient, const float3 slope) {
        return float3(weight * gradient.xy + signal * slope.xy, weight * signal);
    });
}

struct Chart_footprint {
    float2 center;
    float2 dx;
    float2 dy;

    static auto interval(const float2 point, const float2 step, const float2 low, const float2 high, const bool open = false) -> float2 {
        const bool2 moving = step != 0.0F;
        const float2 inverse = safe_div(float2(1.0F), step);
        const float2 a = (low - point) * inverse;
        const float2 b = (high - point) * inverse;
        const bool2 inside = open ? (point > low) & (point < high) : (point >= low) & (point <= high);
        const float2 lo = metal::select(float2(0.0F), metal::min(a, b), moving);
        const float2 hi = metal::select(float2(inside), metal::max(a, b), moving);
        const float start = metal::max(0.0F, metal::max(lo.x, lo.y));
        const float end = metal::max(start, metal::min(1.0F, metal::min(hi.x, hi.y)));
        return float2(start, end);
    }

    auto span() const -> float2 { return metal::abs(dx) + metal::abs(dy); }

    auto rectangular() const -> bool { return (dx.x == 0.0F && dy.y == 0.0F) || (dx.y == 0.0F && dy.x == 0.0F); }

    auto moments(const float2 low, const float2 high) const -> metal::float2x3 {
        const float2 reach = 0.5F * span();
        const float2 delta = center * center + (dx * dx + dy * dy) / 12.0F;
        const bool interior = metal::all(center - reach >= low) && metal::all(center + reach < high);
        const bool exterior = metal::any(center + reach < low) || metal::any(center - reach >= high);
        const float det = dx.x * dy.y - dx.y * dy.x;
        const float2 along = metal::length_squared(dx) >= metal::length_squared(dy) ? dx : dy;
        const float major = metal::length(along);
        const auto line = [&] {
            const float2 axis = safe_normalize(along);
            const float narrow = metal::abs(metal::dot(axis, dx + dy - along));
            const float edge = 0.5F * (major + narrow);
            const float shoulder = 0.5F * (major - narrow);
            const auto band = [&](const float a, const float b, const float wa, const float wb) {
                const float2 clip = interval(center + axis * a, axis * (b - a), low, high);
                const float width = clip.y - clip.x;
                const float mid = 0.5F * (clip.x + clip.y);
                const auto sample = [&](const float t) {
                    const float2 x = center + axis * metal::mix(a, b, t);
                    const float weight = metal::mix(wa, wb, t);
                    return weight * metal::float2x3(float3(1.0F, x.x, x.x * x.x), float3(1.0F, x.y, x.y * x.y));
                };
                const float node = width * (0.5F * metal::rsqrt(3.0F));
                return 0.5F * width * (b - a) * (sample(mid - node) + sample(mid + node));
            };
            return (band(-edge, -shoulder, 0.0F, 1.0F) + band(-shoulder, shoulder, 1.0F, 1.0F) + band(shoulder, edge, 1.0F, 0.0F)) / major;
        };
        const auto polygon = [&] {
            const float2 dy_ccw = metal::copysign(1.0F, det) * dy;
            const metal::float2x2 inverse(float2(dy_ccw.y, -dx.y) / metal::abs(det), float2(-dy_ccw.x, dx.x) / metal::abs(det));
            const auto integral = [](const float2 a, const float2 b) {
                const float2 sum = a + b;
                const float2 square = a * a + b * b;
                const float2 outward(b.y - a.y, a.x - b.x);
                return metal::float2x3(outward.x * float3(0.5F * sum.x, (square.x + a.x * b.x) / 6.0F, sum.x * square.x / 12.0F),
                    outward.y * float3(0.5F * sum.y, (square.y + a.y * b.y) / 6.0F, sum.y * square.y / 12.0F));
            };
            const auto edge = [&](const float2 a, const float2 b, const bool box) {
                const float2 step = b - a;
                const float2 clip = box ? interval(inverse * (a - center), inverse * step, float2(-0.5F), float2(0.5F), true) : interval(a, step, low, high);
                return integral(a + clip.x * step, a + clip.y * step);
            };
            const auto boundary = [&](const float2 origin, const float2 u, const float2 v, const bool box) {
                const float2 a = origin + u;
                const float2 b = origin + v;
                const float2 c = a + v;
                return edge(origin, a, box) + edge(a, c, box) + edge(c, b, box) + edge(b, origin, box);
            };
            const float2 size = high - low;
            return (boundary(center - 0.5F * (dx + dy_ccw), dx, dy_ccw, false) + boundary(low, float2(size.x, 0.0F), float2(0.0F, size.y), true)) / metal::abs(det);
        };
        const auto direct = [&] {
            const float covered = float(metal::all(center >= low) && metal::all(center < high));
            return covered * metal::float2x3(float3(1.0F, center.x, delta.x), float3(1.0F, center.y, delta.y));
        };
        const auto box = [&] {
            const float2 a = metal::clamp(center - reach, low, high);
            const float2 b = metal::clamp(center + reach, low, high);
            const float2 width = b - a;
            const float2 middle = 0.5F * (a + b);
            const float2 measure = safe_div(width, 2.0F * reach, float2((center >= low) & (center < high)));
            const float2 square = middle * middle + width * width / 12.0F;
            return (measure.x * measure.y) * metal::float2x3(float3(1.0F, middle.x, square.x), float3(1.0F, middle.y, square.y));
        };
        const auto skewed = [&] { return metal::abs(det) < 0x1p-9F * major * major ? line() : polygon(); };
        const auto integrated = [&] { return rectangular() ? box() : skewed(); };
        return interior || exterior || major < 0x1p-12F ? direct() : integrated();
    }
};

struct Paper {
    shader_paper record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float lift = 0.13F * record.scale;
        const float width = 5.0F * record.scale;
        const device shader_paper_fold* const folds = field.items<shader_paper_fold>();
        const auto crease = [&](const uint index, const metal::float3x3 accumulated) {
            const shader_paper_fold profile = folds[index];
            const float2 normal = bearing(profile.angle);
            const float position = metal::dot(at.point.xy - profile.center, normal) / width;
            const float2 steps = at.differential(float3(normal, 0.0F)) / width;
            const float reach = 0.5F * metal::dot(metal::abs(steps), float2(1.0F));
            const float period = 2.0F * (1.0F + reach + metal::abs(position));
            const float4 moments = metal::abs(position) < 1.0F + reach ? Band_profile{1.0F / period}(position / period, steps / period) : float4(0.0F);
            const float3 ridge(normal * moments.z / width, moments.y);
            const float slope = lift * profile.relief / width;
            const float power = slope * slope * metal::max(0.0F, moments.w - moments.z * moments.z);
            return accumulated + metal::float3x3(profile.relief * ridge, metal::abs(profile.relief) * ridge, float3(-power * axial_moment(normal), power));
        };
        const auto folded = fold(0U, record.folds, 1U, metal::float3x3(0.0F), crease);
        const float pressed = metal::saturate(folded[1].z);
        const float2 pressure_slope = folded[1].xy * float(pressed < 1.0F);
        const auto pulp = [&](const float2 frequency, const uint stream, const float strength) {
            const float2 scale = frequency / record.scale;
            const float response = detail_weight(planar_width(at, scale));
            const float3 signal = response > 0.0F && strength != 0.0F ? strength * response * planar_noise_slope(at.point.xy * scale, branch(field.finish.seed, stream)) : float3(0.0F);
            const float2 slope = 0.5F * lift * strength * scale;
            return metal::float2x3(signal * float3(scale, 1.0F), float3(slope * slope, 1.0F - response * response));
        };
        const auto formation = pulp(float2(0.15F, 0.27F), 0U, 0.45F * record.fiber);
        const auto fibers = pulp(float2(0.35F, 4.5F), 1U, record.fiber);
        const auto tooth = pulp(float2(2.3F, 2.8F), 2U, record.tooth);
        const float pack = metal::clamp(1.0F + (0.55F / 0.45F) * formation[0].z, 0.45F, 1.55F);
        const float2 pack_slope = (0.55F / 0.45F) * formation[0].xy * float(pack > 0.45F && pack < 1.55F);
        const float2 press_loss(0.4F, 0.8F);
        const float2 packing = pack * (1.0F - press_loss * pressed);
        const auto compressed = [&](const float3 residue, const uint layer) {
            const float2 gain_slope = pack_slope * (1.0F - press_loss[layer] * pressed) - pack * press_loss[layer] * pressure_slope;
            return packing[layer] * residue + float3(residue.z * gain_slope, 0.0F);
        };
        const float3 fiber = compressed(fibers[0], 0U);
        const float3 tooth_relief = compressed(tooth[0], 1U);
        const float phase = metal::fract(at.point.y / record.laid);
        const float2 laid = harmonic(at, phase, float3(0.0F, 1.0F / record.laid, 0.0F));
        const float laid_height = 0.2F * record.fiber;
        const float laid_rate = (2.0F * M_PI_F) * laid_height / record.laid * (1.0F - pressed);
        const float3 laid_sheet(float2(0.0F, -laid_rate * laid.y * metal::sinpi(2.0F * phase)) - laid_height * laid.x * pressure_slope, laid_height * (1.0F - pressed) * laid.x);
        const float3 relief = formation[0] + fiber + tooth_relief + laid_sheet + folded[0];
        const float shade = metal::max(0.0F, 1.0F + 0.10F * formation[0].z + 0.04F * fiber.z + 0.015F * laid_sheet.z);
        const float2 laid_power(0.0F, 0.5F * lift * lift * laid_rate * laid_rate);
        const float2 fiber_power = fibers[1].xy * (packing.x * packing.x);
        const float2 tooth_power = tooth[1].xy * (packing.y * packing.y);
        const float2 power = formation[1].xy * formation[1].z + fiber_power * fibers[1].z + tooth_power * tooth[1].z + laid_power * (1.0F - laid.y * laid.y);
        const float2 texture = formation[1].xy + fiber_power + tooth_power + laid_power;
        const float2 direction = safe_div(folded[2].xy + float2(texture.y - texture.x, 0.0F), float2(folded[2].z + texture.x + texture.y));
        const float roughness = variance_roughness(field.finish.roughness * (1.0F - 0.17F * pressed + 0.08F * tooth_relief.z), folded[2].z + power.x + power.y);
        return field.built(record.tint * float4(float3(shade), 1.0F),
            lift * relief.z,
            roughness,
            float4(fiber.z, tooth_relief.z, laid.x, folded[0].z),
            direction,
            1.0F,
            0.0F,
            1.0F,
            float4(lift * relief.xy, 0.0F, 0.0F));
    }
};

struct Timber {
    shader_timber record;

    struct Face {
        float4 color;
        float4 morphology;
        float4 response;

        auto operator+(const Face other) const -> Face { return {color + other.color, morphology + other.morphology, response + other.response}; }

        auto operator*(const float factor) const -> Face { return {color * factor, morphology * factor, response * factor}; }
    };

    static auto vessel_sizes() -> float3 { return float3(0.07F, 0.22F, 0.32F); }

    auto axial_spread() const -> float {
        const float bend = record.bend_frequency * record.fiber_distortion;
        return 1.5F * bend * bend;
    }

    auto rings(const Material_field field, const float radius) const -> float2 {
        const float year = metal::floor(radius);
        const float last = (field.drawn(float2(year, 0.0F), 6U).x - 0.5F) * float(year > 0.0F);
        const float next = field.drawn(float2(year + 1.0F, 0.0F), 6U).x - 0.5F;
        const float t = radius - year;
        const float variation = 0.5F * metal::saturate(record.growth_variation);
        const float width = 6.0F * t * (1.0F - t);
        return float2(radius + variation * metal::mix(last, next, t * t * (3.0F - 2.0F * t)), 1.0F + variation * (next - last) * width);
    }

    static auto vessel_profile(const float flush) -> float2 { return metal::mix(float2(0.52F, 0.46F), float2(1.0F, 0.88F), flush); }

    auto mean_lumens(const float flush) const -> float4 {
        const auto mean = [&](const float spring) {
            const float2 profile = vessel_profile(spring);
            const float2 limits = vessel_sizes().xy;
            const float2 radius = limits * profile.x;
            const float square = uniform_mean_square(radius);
            const float cube = 0.25F * (radius.x + radius.y) * metal::dot(radius, radius);
            return (M_PI_F * profile.y)
                   * float4(square,
                       0.5F * cube / limits.y * (1.0F - record.plate_rise * record.plate_share),
                       square * (1.0F - record.plate_rise * (2.0F - record.plate_rise) * record.plate_share),
                       0.5F * record.plate_share * square);
        };
        return metal::mix(mean(0.0F), mean(1.0F), flush);
    }

    static auto vessel_bowl(const float2 delta, const float radius, const float aperture, const float2 axis, const float reach, const float slender) -> float3 {
        const auto line = [&] {
            const float u = metal::dot(delta, axis) / radius;
            const float v = metal::dot(delta, float2(-axis.y, axis.x)) / radius;
            const float chord = metal::sqrt(metal::max(0.0F, 1.0F - v * v));
            const float2 ends = metal::clamp(u + float2(-reach, reach) / radius, -chord, chord);
            const float covered = metal::saturate((ends.y - ends.x) * radius / (2.0F * reach));
            const float center = 0.5F * (ends.x + ends.y);
            const float square = center * center + v * v;
            const float second = covered * (square + (ends.y - ends.x) * (ends.y - ends.x) / 12.0F);
            return float3(covered, metal::max(0.0F, covered - second), 2.0F * metal::max(0.0F, second - covered * covered * square));
        };
        const auto round = [&] { return disc_bowl(delta, radius, aperture); };
        const auto sliced = [&] { return slender < 1.0F ? metal::mix(round(), line(), slender) : line(); };
        return slender > 0.0F && reach > 0x1p-12F ? sliced() : round();
    }

    auto face(const Material_field field, const float2 direction, const float latewood, const float rays, const float4 pores, const float2 fiber, const float tone, const float projection) const
        -> Face {
        const float lumen = metal::max(0.0F, pores.x - pores.w);
        const float4 dense = metal::mix(record.earlywood, record.latewood, metal::saturate(record.contrast));
        const float4 tissue = metal::mix(metal::mix(record.earlywood, dense, latewood), record.earlywood, 0.58F * rays);
        const float age = metal::saturate(record.age * (0.25F + 0.6F * lumen + 0.25F * (1.0F - latewood)));
        const float4 wood = metal::mix(tissue, record.patina, age);
        const float shade = metal::max(0.0F, 1.0F + 0.07F * fiber.x + 0.18F * tone + 0.08F * rays - 0.46F * lumen);
        const float depth = 0.095F * record.pore_depth;
        const float height = record.ring_spacing * ((0.012F + 0.027F * age) * (latewood - record.latewood_fraction) + record.tissue_relief * fiber.x + 0.014F * rays - depth * pores.y);
        const float2 intrinsic = metal::saturate(field.finish.roughness * (float2(1.04F, 0.89F) + 0.13F * age + 0.23F * lumen - 0.08F * rays));
        const float2 alpha = intrinsic * intrinsic;
        const float slope = depth / (vessel_sizes().z * vessel_sizes().y);
        const float variance = metal::mix(alpha.x * alpha.x, alpha.y * alpha.y, latewood) + 2.0F * slope * slope * pores.z * projection + fiber.y;
        return {premultiply(wood * float4(float3(shade), 1.0F)), float4(latewood, rays, pores.x, height), float4(direction, variance, 1.0F)};
    }

    auto ray_sheets(const Material_field field, const float phase, const float span, const float width, const float3 axial) const -> float {
        const float resolved = detail_weight(span);
        const auto gathered = [&] {
            const float sector = metal::floor(phase);
            const float local = phase - sector;
            const float step = metal::max(span, 0x1p-12F);
            const auto sheet = [&](const float offset) {
                const float key = float(cell_index(sector + offset, record.ray_count));
                const float4 mark = field.drawn(float2(key, 0.0F), 5U);
                const float center = offset + 0.25F + 0.5F * mark.x;
                const float radius = width * (0.3F + 0.4F * mark.y);
                const float lower = metal::max(local - 0.5F * step, center - radius);
                const float upper = metal::min(local + 0.5F * step, center + radius);
                const float area = metal::saturate((upper - lower) / step);
                const float length = metal::mix(1.8F, 8.0F, mark.z);
                return area * Band_profile{0.26F}(axial.x / length + mark.w, axial.yz / length).x;
            };
            return sheet(-1.0F) + sheet(0.0F) + sheet(1.0F);
        };
        return metal::mix(0.52F * width, resolved > 0.0F ? gathered() : 0.0F, resolved);
    }

    auto stock(const Material_field field, const Surface_location at, const metal::float3x3 frame, const metal::float3x3 chart, const float2 board, const bool shared) const -> Face {
        const float4 draw = shared ? float4(0.5F) : field.drawn(board, 1U);
        const float width = metal::length(record.board * frame[1].xy);
        const float3 offset = (1.0F - float(shared)) * float3(draw.x * metal::length(record.board), (draw.y - 0.5F) * width, (draw.z + 0.5F) * width);
        const float3 delta = at.point - record.stock.xyz - (1.0F - float(shared)) * float3(board * record.board, 0.0F);
        const auto trunk_coordinates = [&](const float3 p) { return (p * frame) / record.ring_spacing; };
        const Surface_location trunk{trunk_coordinates(delta) + offset / record.ring_spacing, trunk_coordinates(at.dx), trunk_coordinates(at.dy)};
        const float3 warp_frequency(record.bend_frequency, 0.37F, 0.37F);
        const Surface_location bent{trunk.point * warp_frequency, trunk.dx * warp_frequency, trunk.dy * warp_frequency};
        const float bend_span = bent.footprint();
        const auto warp = [&](const uint lane) {
            const auto octave = [&](const float frequency) {
                const float4 slope = gradient_noise_slope(bent.point * frequency, branch(field.finish.seed, lane));
                return float4(slope.xyz * (warp_frequency * frequency), slope.w);
            };
            return record.fiber_distortion != 0.0F ? record.fiber_distortion * filtered_octaves(float4(0.0F), 0.0F, {2.0F, 0.55F, 2.2F}, octave) : float4(0.0F);
        };
        const float4 tangential = warp(1U);
        const float4 vertical = warp(2U);
        const float2 radial = trunk.point.yz + float2(tangential.w, vertical.w);
        const float3 across = float3(0.0F, 1.0F, 0.0F) + tangential.xyz;
        const float3 up = float3(0.0F, 0.0F, 1.0F) + vertical.xyz;
        const float2 dx(metal::dot(trunk.dx, across), metal::dot(trunk.dx, up));
        const float2 dy(metal::dot(trunk.dy, across), metal::dot(trunk.dy, up));
        const float radius = metal::length(radial);
        const float bound = 0.5F * (metal::length(dx) + metal::length(dy));
        const float2 radial_normal = safe_div(radial, float2(radius));
        const float2 change = metal::abs(float2(metal::dot(radial_normal, dx), metal::dot(radial_normal, dy)));
        const float curvature = safe_div(bound * bound, metal::max(radius, bound));
        const float ring_fraction = metal::saturate(record.latewood_fraction);
        const float2 growth = rings(field, radius);
        const float2 ring_steps = growth.y * (change + 0.5F * curvature);
        const float latewood = Band_profile{0.5F * ring_fraction}(growth.x + 0.5F * ring_fraction + 0.25F * growth.y * curvature, ring_steps).x;
        const float flush = 0.45F * (1.0F - ring_fraction);
        const float2 angular = float2(-radial_normal.y, radial_normal.x);
        const float angle = metal::precise::atan2(radial.y, radial.x + float(radius == 0.0F));
        const float ray_scale = float(record.ray_count) * (0.5F * M_1_PI_F);
        const float ray_span = (metal::abs(metal::dot(dx, angular)) + metal::abs(metal::dot(dy, angular)) + curvature) * ray_scale / metal::max(radius, bound + FLT_EPSILON);
        const float ray_share = metal::min(0.5F, record.ray_width * ray_scale / metal::max(radius, FLT_EPSILON));
        const float3 ray_normal = safe_normalize(frame * (angular.x * across + angular.y * up));
        const float ray_face = 0.38F + 0.62F * metal::abs(metal::dot(chart[2], ray_normal));
        const float3 axial(trunk.point.x, trunk.dx.x, trunk.dy.x);
        const float rays =
            record.ray_count > 0U && record.ray_visibility > 0.0F ? metal::saturate(record.ray_visibility * ray_face * ray_sheets(field, angle * ray_scale, ray_span, ray_share, axial)) : 0.0F;
        const float3 lumen_sizes = vessel_sizes();
        const float aperture = bound / lumen_sizes.z;
        const float2 lumen_axis = safe_normalize(metal::length_squared(dx) > metal::length_squared(dy) ? dx : dy);
        const float2 widths = metal::abs(float2(metal::dot(lumen_axis, dx), metal::dot(lumen_axis, dy)));
        const float reach = 0.5F * metal::dot(widths, float2(1.0F)) / lumen_sizes.z;
        const float area = metal::abs(dx.x * dy.y - dx.y * dy.x);
        const float slender = 1.0F - metal::smoothstep(0.06F, 0.4F, safe_div(area, bound * bound));
        const auto lumen = [&](const float2 cell, const float2 location) {
            const float4 mark = field.drawn(cell, 3U);
            const float2 center = lumen_sizes.y + (1.0F - 2.0F * lumen_sizes.y) * mark.xy;
            const float phase = rings(field, lumen_sizes.z * metal::length(cell + center)).x;
            const float2 profile = vessel_profile(periodic_band(phase - 0.5F * flush, 0.0F, flush));
            const float r = profile.x * metal::mix(lumen_sizes.x, lumen_sizes.y, mark.z);
            const auto open = [&] {
                const float3 bowl = vessel_bowl(location - center, r, aperture, lumen_axis, reach, slender);
                const float length = lumen_sizes.z * metal::mix(1.1F, 3.2F, mark.z);
                const float plate = Band_profile{0.5F * record.plate_share}(axial.x / length + mark.x, axial.yz / length).x;
                return float4(
                    bowl.x, bowl.y * (r / lumen_sizes.y) * (1.0F - record.plate_rise * plate), bowl.z * (1.0F - record.plate_rise * (2.0F - record.plate_rise) * plate), plate * (bowl.x - bowl.y));
            };
            return mark.w < profile.y ? open() : float4(0.0F);
        };
        const float vessel_flush = Band_profile{0.5F * flush}(growth.x - 0.5F * flush, ring_steps + 0.5F * lumen_sizes.z * growth.y).x;
        const float4 pores = disc_population(radial / lumen_sizes.z, aperture, mean_lumens(vessel_flush), lumen);
        const float3 fiber = safe_normalize(frame * metal::cross(across, up));
        const float3 frequency(0.18F, 3.8F, 3.8F);
        const Surface_location grain{float3(trunk.point.x, radial) * frequency, float3(trunk.dx.x, dx) * frequency, float3(trunk.dy.x, dy) * frequency};
        const float grain_span = grain.footprint();
        const float visible = detail_weight(grain_span);
        const float signal = filtered_gradient(grain.point, grain_span, branch(field.finish.seed, 4U));
        const float projection = 0.5F * (metal::length_squared(((frame * across) * chart).xy) + metal::length_squared(((frame * up) * chart).xy));
        const float power = projection * (0.5F * record.tissue_relief * record.tissue_relief) * frequency.y * frequency.y * (1.0F - visible * visible);
        const float bend_visibility = detail_weight(bend_span);
        const float2 heading = axial_moment((fiber * chart).xy) / (1.0F + axial_spread() * (1.0F - bend_visibility * bend_visibility));
        const float2 ray_heading = axial_moment((safe_normalize(frame * (radial_normal.x * across + radial_normal.y * up)) * chart).xy);
        return face(field, metal::mix(heading, ray_heading, rays), latewood, rays, pores, float2(signal, power), draw.w - 0.5F, projection);
    }

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 azimuth = bearing(-record.cut_angle);
        const float2 pitch = bearing(record.stock.w);
        const float3 along(azimuth * pitch.x, pitch.y);
        const float3 across(-azimuth.y, azimuth.x, 0.0F);
        const metal::float3x3 frame(along, across, metal::cross(along, across));
        const metal::float3x3 axes = surface_axes(at);
        const metal::float3x3 chart = metal::any(axes[2] != 0.0F) ? axes : metal::float3x3(1.0F);
        const bool shared = record.continuous_stock != 0U;
        const float2 board = at.point.xy / record.board;
        const float2 cell = metal::floor(board);
        const float2 local = metal::fract(board) - 0.5F;
        const Chart_footprint footprint{local, at.dx.xy / record.board, at.dy.xy / record.board};
        const float2 span = footprint.span();
        const float2 inset = metal::max(0.0F, 0.5F - record.joint / record.board);
        const float2 average_face = periodic_band(local, span, 2.0F * inset);
        const float coverage = average_face.x * average_face.y;
        const float resolved = 1.0F - metal::smoothstep(0.5F, 1.0F, metal::max(span.x, span.y));
        const auto averaged = [&] {
            const float late = metal::saturate(record.latewood_fraction);
            const float2 tangent = (along * chart).xy;
            const float2 direction = axial_moment(tangent) / (1.0F + axial_spread());
            const float width = metal::length(record.board * across.xy) / record.ring_spacing;
            const float rays = metal::saturate(0.36F * record.ray_visibility * metal::min(0.5F, float(record.ray_count) * (0.5F * M_1_PI_F) * record.ray_width / width));
            const float projection = 1.0F - 0.5F * metal::length_squared(tangent);
            const float power = projection * (0.5F * record.tissue_relief * record.tissue_relief) * (3.8F * 3.8F);
            return face(field, (1.0F - rays) * direction, late, rays, mean_lumens(0.45F * (1.0F - late)), float2(0.0F, power), 0.0F, projection);
        };
        const auto gathered = [&] {
            const float3 normal = chart[2];
            const float2 depth = metal::abs(normal.z) > FLT_EPSILON ? -normal.xy / normal.z : float2(0.0F);
            const auto board_sample = [&](const float2 neighbor) {
                const auto window = Chart_footprint{local - neighbor, footprint.dx, footprint.dy}.moments(-inset, inset);
                const float area = metal::saturate(0.5F * (window[0].x + window[1].x));
                const auto sample = [&] {
                    const float2 center = safe_div(float2(window[0].y, window[1].y), float2(area));
                    const float2 second = safe_div(float2(window[0].z, window[1].z), float2(area));
                    const float2 variance = metal::max(0.0F, second - center * center);
                    const float2 widths = metal::sqrt(metal::saturate(safe_div(12.0F * variance, footprint.dx * footprint.dx + footprint.dy * footprint.dy, float2(1.0F))));
                    const float2 delta = (center + neighbor - local) * record.board;
                    const auto shortened = [&](const float3 step) {
                        const float2 change = (widths - 1.0F) * step.xy;
                        return step + float3(change, metal::dot(depth, change));
                    };
                    const Surface_location portion{at.point + float3(delta, metal::dot(depth, delta)), shortened(at.dx), shortened(at.dy)};
                    return stock(field, portion, frame, chart, cell + neighbor, shared) * area;
                };
                return area > 0.0F ? sample() : Face{};
            };
            const float2 next = metal::select(float2(-1.0F), float2(1.0F), local >= 0.0F);
            return board_sample(float2(0.0F)) + board_sample(next * float2(1.0F, 0.0F)) + board_sample(next * float2(0.0F, 1.0F)) + board_sample(next);
        };
        const Face close = resolved > 0.0F ? gathered() * resolved : Face{};
        const Face broad = resolved < 1.0F ? (shared ? stock(field, at, frame, chart, cell, true) : averaged()) * (coverage * (1.0F - resolved)) : Face{};
        const Face sample = close + broad;
        const float seam = metal::saturate(1.0F - sample.response.w);
        const float4 details = sample.morphology;
        const float joint = metal::mix(field.finish.roughness, 1.0F, 0.3F);
        const float alpha = joint * joint;
        const float roughness = variance_roughness(0.0F, sample.response.z + seam * alpha * alpha);
        const float4 color = unpremultiply(sample.color + premultiply(record.patina, seam));
        return field.built(color, details.w - record.joint * seam, roughness, float4(details.xyz, seam), sample.response.xy);
    }
};

static inline auto material_orientation(const Timber, const float2 moment, const metal::float3x3) -> float2 { return moment; }

struct Fabric {
    shader_fabric record;

    auto crossing(const float2 cell) const -> float {
        const uint index = cell_index(cell.y, record.rows) * record.columns + cell_index(cell.x, record.columns);
        return float((record.warp_on_top[index / 32U] >> (index % 32U)) & 1U);
    }

    struct Yarns {
        Surface_material surface;
        float2 areas;
        float2 dye;
        float2 roughness;
        metal::float2x2 orientation;
        metal::float2x2 slope;
    };

    template <typename Measure>
    auto gather(const float2 first, const uint2 count, const float2 widths, const Measure measure) const -> metal::float3x3 {
        const auto cell = [&](const uint index, const metal::float3x3 held) {
            const float2 offset(index % count.x, index / count.x);
            const float over = crossing(first + offset);
            const auto warp = measure(offset, float2(widths.x, 1.0F));
            const auto weft = measure(offset, float2(1.0F, widths.y));
            const auto overlap = measure(offset, widths);
            const auto area = measure(offset, float2(1.0F));
            return held + metal::float3x3(warp[0] - (1.0F - over) * overlap[0], weft[1] - over * overlap[1], float3(over * area[0].x, 0.0F, 0.0F));
        };
        return fold(0U, count.x * count.y, 1U, metal::float3x3(0.0F), cell);
    }

    auto distribution(const Chart_footprint footprint, const float2 widths) const -> metal::float3x3 {
        const float2 repeat(record.columns, record.rows);
        const auto rectangular = [&] {
            const float2 span = footprint.span();
            const float2 start = metal::fract(footprint.center) - 0.5F - metal::fmod(0.5F * span, repeat);
            const float2 offset = metal::floor(start + 0.5F);
            const float2 lower = start - offset;
            const float2 remaining = metal::fmod(span, repeat);
            const float2 upper = lower + remaining;
            const float2 cycles = metal::floor(span / repeat);
            const uint2 count = uint2(metal::clamp(metal::ceil(lower + 0.5F + span), float2(1.0F), repeat));
            const auto measure = [&](const float2 cell, const float2 width) {
                const auto clipped = [&](const float2 shift) {
                    const float2 a = metal::clamp(lower - shift, -0.5F * width, 0.5F * width);
                    const float2 b = metal::clamp(upper - shift, -0.5F * width, 0.5F * width);
                    const float2 length = b - a;
                    const float2 mid = 0.5F * (a + b);
                    return metal::float3x2(length, length * mid, length * (mid * mid + length * length / 12.0F));
                };
                const auto part = clipped(cell) + clipped(cell + repeat);
                const float2 value = lower - cell;
                const float2 point = float2((value >= -0.5F * width) & (value < 0.5F * width));
                const float2 area = safe_div(cycles * width + part[0], span, point);
                const float2 first = safe_div(part[1], span, point * value);
                const float2 second = safe_div(cycles * width * width * width / 12.0F + part[2], span, point * value * value);
                return metal::float2x3(area.y * float3(area.x, first.x, second.x), area.x * float3(area.y, first.y, second.y));
            };
            return gather(metal::floor(footprint.center) + offset, count, widths, measure);
        };
        const auto oblique = [&] {
            const float2 u = footprint.dx / repeat;
            const float2 v = footprint.dy / repeat;
            const float narrow = metal::abs(u.x * v.y - u.y * v.x) / metal::sqrt(metal::length_squared(u) + metal::length_squared(v));
            const float mixed = metal::smoothstep(1.0F, 4.0F, narrow);
            const float overlap = widths.x * widths.y;
            const float2 area = widths - overlap * float2(1.0F - record.warp_share, record.warp_share);
            const float2 square = area * widths * widths / 12.0F;
            const metal::float3x3 mean(float3(area.x, 0.0F, square.x), float3(area.y, 0.0F, square.y), float3(record.warp_share, 0.0F, 0.0F));
            const auto sampled = [&] {
                const float2 tiles = metal::max(1.0F, metal::ceil(float2(metal::length(footprint.dx), metal::length(footprint.dy)) / 3.0F));
                const uint2 count = uint2(metal::min(tiles, 3.0F));
                const float2 dx = footprint.dx / tiles.x;
                const float2 dy = footprint.dy / tiles.y;
                const float2 reach = 0.5F * (metal::abs(dx) + metal::abs(dy));
                const auto tile = [&](const uint index, const metal::float3x3 held) {
                    const float2 uv = (float2(index % count.x, index / count.x) + 0.5F) / float2(count) - 0.5F;
                    const float2 center = metal::fmod(footprint.center + uv.x * footprint.dx + uv.y * footprint.dy, repeat);
                    const float2 first = metal::floor(center - reach);
                    const uint2 cells = uint2(metal::max(1.0F, metal::ceil(center + reach) - first));
                    const auto measure = [&](const float2 cell, const float2 width) { return Chart_footprint{center - first - cell - 0.5F, dx, dy}.moments(-0.5F * width, 0.5F * width); };
                    return held + gather(first, cells, widths, measure);
                };
                return fold(0U, count.x * count.y, 1U, metal::float3x3(0.0F), tile) / float(count.x * count.y);
            };
            return mixed < 1.0F ? (1.0F - mixed) * sampled() + mixed * mean : mean;
        };
        return footprint.rectangular() ? rectangular() : oblique();
    }

    auto evaluate(const Material_field field, const Surface_location at) const -> Yarns {
        const Chart_footprint footprint{at.point.xy * record.threads, at.dx.xy * record.threads, at.dy.xy * record.threads};
        const float2 p = footprint.center;
        const float2 span = footprint.span();
        const float2 local = metal::fract(p) - 0.5F;
        const float2 widths = metal::select(float2(1.0F), metal::saturate(record.yarn_widths), record.yarn_widths > 0.0F);
        const float2 phase = metal::fmod(p, float2(record.columns, record.rows));
        const metal::float3x3 sample = distribution({phase, footprint.dx, footprint.dy}, widths);
        const float2 areas = metal::saturate(float2(sample[0].x, sample[1].x));
        const float2 weights = safe_div(areas, float2(areas.x + areas.y));
        const float2 mean = metal::clamp(2.0F * safe_div(float2(sample[0].y, sample[1].y), areas * widths), -1.0F, 1.0F);
        const float2 square = metal::clamp(4.0F * safe_div(float2(sample[0].z, sample[1].z), areas * widths * widths), mean * mean, 1.0F);
        const float share = metal::saturate(sample[2].x);
        const float crimp = metal::saturate(record.crimp);
        const float2 sign(1.0F, -1.0F);
        const float2 crimp_resolution = 1.0F - metal::smoothstep(float2(0.25F), float2(1.5F), span.yx);
        const float2 cell = metal::floor(phase);
        const float over = crossing(cell);
        const float2 neighbor(crossing(cell + float2(0.0F, metal::sign(local.y))), crossing(cell + float2(metal::sign(local.x), 0.0F)));
        const float2 change = neighbor - over;
        const float2 middle = over + change * (0.5F - 0.5F * metal::cospi(local.yx));
        const float2 bend = metal::mix(float2(share), middle, crimp_resolution);
        const float2 lift = 1.0F + crimp * (2.0F * bend - 1.0F) * sign;
        const float2 section = (1.0F - square) * lift;
        const float2 slub_frequency(3.0F, 0.42F);
        const float spin_frequency = 0.775F + metal::abs(record.twist) * M_1_PI_F;
        const float2 spin_phase = metal::fract(spin_frequency * p.yx) + M_1_PI_F * metal::asin(mean);
        const auto turn_span = [&](const float2 step) {
            const float2 cross = step / widths;
            const float2 low = metal::asin(metal::clamp(mean - cross, -1.0F, 1.0F));
            const float2 high = metal::asin(metal::clamp(mean + cross, -1.0F, 1.0F));
            return metal::abs(spin_frequency * step.yx + (high - low) * M_1_PI_F);
        };
        const auto window = [](const float2 turns) {
            const auto limited = metal::min(turns, 0.5F);
            return (1.0F - metal::smoothstep(float2(0.25F), float2(0.5F), limited)) * safe_div(metal::sinpi(limited), M_PI_F * limited, float2(1.0F));
        };
        const float2 step_x = turn_span(footprint.dx);
        const float2 step_y = turn_span(footprint.dy);
        const float2 response = window(step_x) * window(step_y);
        const float2 turn = record.twist * metal::sinpi(2.0F * spin_phase);
        const float2 turn_cos = metal::mix(float2(2.0F * metal::rsqrt(1.0F + record.twist * record.twist) - 1.0F), 2.0F / (1.0F + turn * turn) - 1.0F, window(2.0F * step_x) * window(2.0F * step_y));
        const float2 turn_sin = 2.0F * turn * response / (1.0F + turn * turn);
        const metal::float2x2 directions(float2(-turn_cos.x, turn_sin.x), float2(turn_cos.y, turn_sin.y));
        const float variation = metal::saturate(crimp + metal::abs(record.twist));
        const auto slub = [&](const float2 frequency, const uint lane) {
            const float resolved = detail_weight(planar_width(at, record.threads * frequency));
            return resolved > 0.0F && variation > 0.0F ? resolved * planar_noise_slope(p * frequency, branch(field.finish.seed, lane)) : float3(0.0F);
        };
        const float3 warp = slub(slub_frequency, 0U);
        const float3 weft = slub(slub_frequency.yx, 1U);
        const float2 grain(warp.z, weft.z);
        const float2 fiber = variation * grain + 0.25F * turn * response;
        const float2 dye = metal::max(0.0F, 1.0F + 0.06F * fiber);
        const float2 amplitude = record.thread_height * (1.0F + 0.09F * fiber);
        const float2 across = -4.0F * amplitude * lift * record.threads * mean / widths;
        const float2 longitudinal = amplitude * (1.0F - square) * (crimp * M_PI_F * sign * change * metal::sinpi(local.yx) * crimp_resolution * record.threads.yx);
        const float2 spin_height = (0.045F * record.thread_height * record.twist) * section;
        const float2 spin_long = (M_PI_F * spin_frequency) * record.threads.yx * spin_height;
        const float2 spin_across = safe_div(2.0F * record.threads * spin_height, widths * metal::sqrt(1.0F - mean * mean));
        const float2 spin_slope = metal::cospi(2.0F * spin_phase) * response;
        const float2 slub_slope = 0.09F * record.thread_height * variation * section;
        const metal::float2x2 slope(float2(across.x + spin_across.x * spin_slope.x, longitudinal.x + spin_long.x * spin_slope.x) + slub_slope.x * warp.xy * slub_frequency * record.threads,
            float2(longitudinal.y + spin_long.y * spin_slope.y, across.y + spin_across.y * spin_slope.y) + slub_slope.y * weft.xy * slub_frequency.yx * record.threads);
        const float2 max_slope = 4.0F * amplitude * lift * record.threads / widths;
        const float2 variance = max_slope * max_slope * (square - mean * mean) + 0.5F * (spin_long * spin_long + spin_across * spin_across) * (1.0F - response * response);
        const float2 intrinsic = field.finish.roughness * (1.0F + 0.15F * fiber);
        const float2 alpha = intrinsic * intrinsic;
        const float2 fitted = alpha * alpha + variance;
        const float2 roughness = metal::sqrt(metal::sqrt(fitted));
        const float4 warp_color = premultiply(record.warp * float4(float3(dye.x), 1.0F), areas.x);
        const float4 weft_color = premultiply(record.weft * float4(float3(dye.y), 1.0F), areas.y);
        const float height = metal::dot(areas, amplitude * section);
        const auto surface = field.built(unpremultiply(warp_color + weft_color),
            height,
            metal::sqrt(metal::sqrt(metal::dot(weights, fitted))),
            float4(share, areas, metal::dot(weights, grain)),
            directions * weights,
            float(areas.x + areas.y > 0.0F),
            0.0F,
            1.0F,
            float4(slope * weights, 0.0F, 0.0F));
        return {surface, areas, dye, roughness, directions, slope};
    }

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material { return evaluate(field, at).surface; }
};

#endif
