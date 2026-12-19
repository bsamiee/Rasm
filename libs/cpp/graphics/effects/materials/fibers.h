#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/profiles.h"

struct Paper {
    shader_paper record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float lift = 0.13F * record.scale;
        const float width = 5.0F * record.scale;
        const device shader_paper_fold* const folds = field.items<shader_paper_fold>();
        const auto crease = [&](const uint index, const float3 accumulated) {
            const shader_paper_fold profile = folds[index];
            const float2 normal = bearing(profile.angle) / width;
            const float position = metal::dot(at.point.xy - profile.center, normal);
            const float2 steps = metal::abs(at.differential(float3(normal, 0.0F)));
            const float reach = 0.5F * metal::dot(steps, float2(1.0F));
            const float period = 2.0F * (1.0F + reach + metal::abs(position));
            const float4 moments = metal::abs(position) < 1.0F + reach ? Band_profile{1.0F / period}(position / period, steps / period) : float4(0.0F);
            const float slope = lift * profile.relief / width;
            return accumulated + float3(profile.relief * moments.y, metal::abs(profile.relief) * moments.y, slope * slope * metal::max(0.0F, moments.w - moments.z * moments.z));
        };
        const float3 folded = fold(0U, record.folds, 1U, float3(0.0F), crease);
        const float pressed = metal::saturate(folded.y);
        const auto pulp = [&](const float2 frequency, const uint stream, const float strength) {
            const float2 scale = frequency / record.scale;
            const float response = detail_weight(planar_width(at, scale));
            const float signal = response > 0.0F && strength != 0.0F ? strength * response * gradient_noise(at.point.xy * scale, branch(field.finish.seed, stream)) : 0.0F;
            const float slope = 0.5F * lift * strength * metal::length(scale);
            return float2(signal, slope * slope * (1.0F - response * response));
        };
        const float2 formation = pulp(float2(0.15F, 0.27F), 0U, record.fiber);
        const float packing = metal::clamp(1.0F + 0.55F * formation.x, 0.45F, 1.55F);
        const float2 fibers = pulp(float2(0.35F, 4.5F), 1U, record.fiber * packing * (1.0F - 0.4F * pressed));
        const float2 tooth = pulp(float2(2.3F, 2.8F), 2U, record.tooth * packing * (1.0F - 0.8F * pressed));
        const float3 laid_axis(0.0F, 1.0F / record.laid, 0.0F);
        const float2 laid = harmonic(at, metal::dot(at.point, laid_axis), laid_axis);
        const float laid_height = 0.2F * record.fiber * (1.0F - pressed);
        const float laid_slope = (2.0F * M_PI_F) * lift * laid_height / record.laid;
        const float grain = 0.45F * formation.x + fibers.x + tooth.x + laid_height * laid.x;
        const float shade = metal::max(0.0F, 1.0F + 0.045F * formation.x + 0.04F * fibers.x + 0.015F * laid_height * laid.x);
        const float variance = folded.z + (0.45F * 0.45F) * formation.y + fibers.y + tooth.y + 0.5F * laid_slope * laid_slope * (1.0F - laid.y * laid.y);
        const float roughness = variance_roughness(field.finish.roughness * (1.0F - 0.17F * pressed + 0.08F * tooth.x), variance);
        return field.built(record.tint * float4(float3(shade), 1.0F), lift * (grain + folded.x), roughness, float4(fibers.x, tooth.x, laid.x, folded.x));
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
        const auto boundary = [&](const float index) { return (field.drawn(float2(index, 0.0F), 6U).x - 0.5F) * float(index > 0.0F); };
        const float last = boundary(year);
        const float next = boundary(year + 1.0F);
        const float t = radius - year;
        const float variation = 0.5F * metal::saturate(record.growth_variation);
        const float width = 6.0F * t * (1.0F - t);
        return float2(radius + variation * metal::mix(last, next, metal::smoothstep(0.0F, 1.0F, t)), 1.0F + variation * (next - last) * width);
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
        const auto sliced = [&] { return slender < 1.0F ? metal::mix(line(), disc_bowl(delta, radius, aperture), slender) : line(); };
        return slender > 0.0F && reach > 0x1p-12F ? sliced() : disc_bowl(delta, radius, aperture);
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

    auto ray_sheets(const Material_field field, const float phase, const float span, const float width, const float2 axial) const -> float {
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
                return area * periodic_band(axial.x / length + mark.w, axial.y / length + 0.12F, 0.52F);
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
            return record.fiber_distortion != 0.0F ? record.fiber_distortion * filtered_octaves(float4(0.0F), bend_span, {2.0F, 0.55F, 2.2F}, octave) : float4(0.0F);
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
        const float change = metal::abs(metal::dot(radial_normal, dx)) + metal::abs(metal::dot(radial_normal, dy));
        const float curvature = safe_div(bound * bound, metal::max(radius, bound));
        const float ring_fraction = metal::saturate(record.latewood_fraction);
        const float2 growth = rings(field, radius);
        const float ring_span = growth.y * (change + curvature);
        const float band_span = ring_span + 0.25F * metal::min(ring_fraction, 1.0F - ring_fraction);
        const float latewood = periodic_band(growth.x + 0.5F * ring_fraction, band_span, ring_fraction);
        const float flush = 0.45F * (1.0F - ring_fraction);
        const float2 angular = float2(-radial_normal.y, radial_normal.x);
        const float angle = metal::precise::atan2(radial.y, radial.x + float(radius == 0.0F));
        const float ray_scale = float(record.ray_count) * (0.5F * M_1_PI_F);
        const float ray_span = (metal::abs(metal::dot(dx, angular)) + metal::abs(metal::dot(dy, angular)) + curvature) * ray_scale / metal::max(radius, bound + FLT_EPSILON);
        const float ray_share = metal::min(0.5F, record.ray_width * ray_scale / metal::max(radius, FLT_EPSILON));
        const float3 ray_normal = safe_normalize(frame * (angular.x * across + angular.y * up));
        const float ray_face = 0.38F + 0.62F * metal::abs(metal::dot(chart[2], ray_normal));
        const float2 axial(trunk.point.x, metal::abs(trunk.dx.x) + metal::abs(trunk.dy.x));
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
                const float plate = periodic_band(axial.x / length + mark.x, axial.y / length + 0.25F * record.plate_share, record.plate_share);
                return float4(
                    bowl.x, bowl.y * (r / lumen_sizes.y) * (1.0F - record.plate_rise * plate), bowl.z * (1.0F - record.plate_rise * (2.0F - record.plate_rise) * plate), plate * (bowl.x - bowl.y));
            };
            return mark.w < profile.y ? open() : float4(0.0F);
        };
        const float vessel_flush = periodic_band(growth.x - 0.5F * flush, ring_span + lumen_sizes.z * growth.y, flush);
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
        const float2 span = metal::max(planar_span(at) / record.board, 0x1p-12F);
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
                const float2 lower = metal::max(local - 0.5F * span, neighbor - inset);
                const float2 upper = metal::min(local + 0.5F * span, neighbor + inset);
                const float2 widths = metal::saturate((upper - lower) / span);
                const float area = widths.x * widths.y;
                const auto sample = [&] {
                    const float2 delta = (0.5F * (upper + lower) - local) * record.board;
                    const auto shortened = [&](const float3 step) {
                        const float2 change = (widths - 1.0F) * step.xy;
                        return step + float3(change, metal::dot(depth, change));
                    };
                    const Surface_location window{at.point + float3(delta, metal::dot(depth, delta)), shortened(at.dx), shortened(at.dy)};
                    return stock(field, window, frame, chart, cell + neighbor, shared) * area;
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

    auto crossing_average(const float2 point, const float2 span, const float2 widths) const -> float2 {
        const float2 repeat(record.columns, record.rows);
        const float2 remainder = metal::fmod(span, repeat);
        const float2 cycles = metal::floor(span / repeat);
        const float2 start = metal::fract(point) - metal::fmod(0.5F * span, repeat);
        const float2 lower = metal::fract(start);
        const float2 upper = lower + remainder;
        const float2 cell = metal::floor(point) + metal::floor(start);
        const uint2 taps = uint2(metal::min(repeat, metal::ceil(lower + span)));
        const auto accumulate = [&](const uint index, const float2 total) {
            const float2 offset(index % taps.x, index / taps.x);
            const auto area = [&](const float2 width) {
                const float2 inset = 0.5F * (1.0F - width);
                const auto partial = [&](const float2 shift) { return metal::max(0.0F, metal::min(upper - shift, 1.0F - inset) - metal::max(lower - shift, inset)); };
                const float2 coverage = (cycles * width + partial(offset) + partial(offset + repeat)) / span;
                return coverage.x * coverage.y;
            };
            return crossing(cell + offset) > 0.0F ? total + float2(area(float2(1.0F)), area(widths)) : total;
        };
        const bool whole = metal::all(remainder == 0.0F);
        return whole ? record.warp_share * float2(1.0F, widths.x * widths.y) : fold(0U, taps.x * taps.y, 1U, float2(0.0F), accumulate);
    }

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 p = at.point.xy * record.threads;
        const float2 span = metal::max(planar_span(at) * record.threads, 0x1p-12F);
        const float2 local = metal::fract(p) - 0.5F;
        const float2 phase = metal::fmod(p, float2(record.columns, record.rows));
        const float2 cell = metal::floor(phase);
        const float2 widths = metal::select(float2(1.0F), metal::saturate(record.yarn_widths), record.yarn_widths > 0.0F);
        const float2 cover = periodic_band(local, span, widths);
        const auto cross_section = [&](const float2 axis) { return metal::clamp(2.0F * axis / widths, -1.0F, 1.0F); };
        const float2 diameter = cross_section(local);
        const float2 square = safe_div(periodic_average(p,
                                           span,
                                           widths / 3.0F,
                                           diameter * diameter,
                                           [&](const float2 t) {
                                               const float2 u = cross_section(t - 0.5F);
                                               return widths * (1.0F + u * u * u) / 6.0F;
                                           }),
            cover);
        const float2 mean = safe_div(periodic_average(p,
                                         span,
                                         float2(0.0F),
                                         diameter,
                                         [&](const float2 t) {
                                             const float2 u = cross_section(t - 0.5F);
                                             return 0.25F * widths * (u * u - 1.0F);
                                         }),
            cover);
        const float2 crossing_area = crossing_average(phase, span, widths);
        const float overlap = cover.x * cover.y;
        const float warp_area = metal::clamp(crossing_area.y, 0.0F, overlap);
        const float2 visible = cover * (1.0F - cover.yx) + float2(warp_area, overlap - warp_area);
        const float coverage = visible.x + visible.y;
        const float2 weights = safe_div(visible, float2(coverage));
        const float crimp = metal::saturate(record.crimp);
        const float share = metal::saturate(crossing_area.x);
        const float2 crimp_resolution = 1.0F - metal::smoothstep(float2(0.25F), float2(1.5F), span.yx);
        const auto crimped = [&] {
            const float over = crossing(cell);
            const float2 adjacent(crossing(cell + float2(0.0F, metal::sign(local.y))), crossing(cell + float2(metal::sign(local.x), 0.0F)));
            return metal::mix(float2(over), adjacent, 0.5F - 0.5F * metal::cospi(local.yx));
        };
        const float2 bend = metal::mix(float2(share), crimp > 0.0F && metal::any(crimp_resolution > 0.0F) ? crimped() : float2(share), crimp_resolution);
        const float2 profile = (1.0F - square) * (1.0F + crimp * (2.0F * bend - 1.0F) * float2(1.0F, -1.0F));
        const float2 slub_frequency(3.0F, 0.42F);
        const float2 slub(filtered_gradient(p * slub_frequency, planar_width(at, record.threads * slub_frequency), field.finish.seed),
            filtered_gradient(p * slub_frequency.yx, planar_width(at, record.threads * slub_frequency.yx), branch(field.finish.seed, 1U)));
        const float spin_frequency = 0.775F + metal::abs(record.twist) * M_1_PI_F;
        const float2 spin_phase = metal::fract(spin_frequency * p.yx) + M_1_PI_F * metal::asin(diameter);
        const auto turn_span = [&](const float2 step) {
            const float2 upper = metal::asin(cross_section(local + 0.5F * step));
            const float2 lower = metal::asin(cross_section(local - 0.5F * step));
            return metal::abs(spin_frequency * step.yx + M_1_PI_F * (upper - lower));
        };
        const float2 along_x = turn_span(at.dx.xy * record.threads);
        const float2 along_y = turn_span(at.dy.xy * record.threads);
        const auto window = [](const float2 turns) {
            const float2 limited = metal::min(turns, 0.5F);
            return (1.0F - metal::smoothstep(float2(0.25F), float2(0.5F), limited)) * safe_div(metal::sinpi(limited), M_PI_F * limited, float2(1.0F));
        };
        const float2 response = window(along_x) * window(along_y);
        const float2 turn = record.twist * metal::sinpi(2.0F * spin_phase);
        const float2 denominator = 1.0F + turn * turn;
        const float mean_cosine = 2.0F * metal::rsqrt(1.0F + record.twist * record.twist) - 1.0F;
        const float2 cosine = metal::mix(float2(mean_cosine), 2.0F / denominator - 1.0F, window(2.0F * along_x) * window(2.0F * along_y));
        const float2 sine = 2.0F * turn / denominator * response;
        const float2 orientation(weights.y * cosine.y - weights.x * cosine.x, metal::dot(weights, sine));
        const float2 spin = turn * response;
        const float variation = metal::saturate(crimp + metal::abs(record.twist));
        const float2 fiber = variation * slub + 0.25F * spin;
        const float2 dyed = metal::max(0.0F, 1.0F + 0.06F * fiber);
        const float2 colored = visible * float2(record.warp.a, record.weft.a);
        const float alpha = colored.x + colored.y;
        const float3 pigment = record.warp.rgb * (colored.x * dyed.x) + record.weft.rgb * (colored.y * dyed.y);
        const float4 color(safe_div(pigment, float3(alpha)), alpha);
        const float height = record.thread_height * metal::dot(visible, profile * (1.0F + 0.09F * fiber));
        const float2 slopes = 4.0F * record.thread_height * record.threads / widths;
        const float2 twist_slope = (0.045F * M_PI_F * record.thread_height * record.twist * spin_frequency) * record.threads.yx * profile;
        const float variance = metal::dot(weights, slopes * slopes * metal::max(0.0F, square - mean * mean) + 0.5F * twist_slope * twist_slope * (1.0F - response * response));
        const float roughness = variance_roughness(field.finish.roughness * (1.0F + 0.15F * metal::dot(weights, fiber)), variance);
        return field.built(color, height, roughness, float4(share, visible, metal::dot(weights, slub)), orientation, float(coverage > 0.0F));
    }
};

#endif
