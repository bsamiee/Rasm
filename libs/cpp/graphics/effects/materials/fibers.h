#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/grains.h"

struct Paper {
    shader_paper record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float lift = 0.13F * record.scale;
        const device shader_paper_fold* const folds = field.items<shader_paper_fold>();
        const auto crease = [&](const uint index, const float accumulated) {
            const shader_paper_fold profile = folds[index];
            const float2 normal = bearing(profile.angle);
            const float width = 5.0F * record.scale;
            const float position = metal::dot(at.point.xy - profile.center, normal) / width;
            const float2 steps = metal::abs(at.differential(float3(normal / width, 0.0F)));
            const float wide = metal::max(steps.x, steps.y);
            const float narrow = metal::min(steps.x, steps.y);
            const float bump = 0.5F * (1.0F + metal::cospi(metal::clamp(position, -1.0F, 1.0F)));
            const auto averaged = [&] {
                const float2 ends = metal::clamp(position + float2(-0.5F, 0.5F) * wide, -1.0F, 1.0F);
                const float2 area = 0.5F * (ends + M_1_PI_F * metal::sinpi(ends));
                return (area.y - area.x) / wide;
            };
            const auto integrated = [&] {
                const float2 reach = 0.5F * float2(wide + narrow, wide - narrow);
                const auto primitive = [](const float2 p) {
                    const float2 t = metal::clamp(p, -1.0F, 1.0F);
                    return 0.25F * (t + 1.0F) * (t + 1.0F) - 0.5F * M_1_PI_F * M_1_PI_F * (metal::cospi(t) + 1.0F) + metal::max(p - 1.0F, 0.0F);
                };
                const float2 area = primitive(position + reach) + primitive(position - reach);
                return (area.x - area.y) / (wide * narrow);
            };
            const float filtered = narrow > 0x1p-6F ? integrated() : wide > 0x1p-10F ? averaged() : bump;
            return accumulated + profile.relief * metal::saturate(filtered);
        };
        const auto pulp = [&](const float2 frequency, const uint seed, const float strength) {
            const float2 scale = frequency / record.scale;
            const float span = planar_width(at, scale);
            const float response = detail_weight(span);
            const float signal = strength * filtered_gradient(at.point.xy * scale, span, seed);
            const float slope = lift * strength * metal::length(scale);
            return float2(signal, slope * slope * (1.0F - response * response));
        };
        const float2 fibers = pulp(float2(0.35F, 4.5F), field.finish.seed, record.fiber);
        const float2 tooth = pulp(float2(2.3F), branch(field.finish.seed, 1U), record.tooth);
        const float3 laid_axis(0.0F, 1.0F / record.laid, 0.0F);
        const float2 laid = harmonic(at, metal::dot(at.point, laid_axis), laid_axis);
        const float folded = fold(0U, record.folds, 1U, 0.0F, crease);
        const float grain = fibers.x + tooth.x + 0.2F * record.fiber * laid.x;
        const float shade = metal::max(0.0F, 1.0F + 0.06F * grain - 0.08F * folded);
        const float roughness = variance_roughness(field.finish.roughness, 0.25F * (fibers.y + tooth.y));
        return field.built(record.tint * float4(float3(shade), 1.0F), lift * (grain + folded), roughness, float4(fibers.x, tooth.x, laid.x, folded));
    }
};

struct Timber {
    shader_timber record;

    struct Face {
        float4 color;
        float4 morphology;
        float2 orientation;
        float coverage;

        auto operator+(const Face other) const -> Face { return {color + other.color, morphology + other.morphology, orientation + other.orientation, coverage + other.coverage}; }

        auto operator*(const float factor) const -> Face { return {color * factor, morphology * factor, orientation * factor, coverage * factor}; }
    };

    auto stock(const Material_field field, const Surface_location at, const metal::float3x3 frame, const metal::float3x3 chart, const float2 board, const bool shared) const -> Face {
        const float4 draw = field.drawn(board, 1U);
        const float width = metal::length(record.board * frame[1].xy);
        const float3 offset = (1.0F - float(shared)) * float3(draw.x * metal::length(record.board), (draw.y - 0.5F) * width, (draw.z + 0.5F) * width);
        const float3 delta = at.point - record.stock.xyz - (1.0F - float(shared)) * float3(board * record.board, 0.0F);
        const auto trunk_coordinates = [&](const float3 p) { return (p * frame) / record.ring_spacing; };
        const Surface_location trunk{trunk_coordinates(delta) + offset / record.ring_spacing, trunk_coordinates(at.dx), trunk_coordinates(at.dy)};
        const float3 warp_frequency(0.08F, 0.37F, 0.37F);
        const Surface_location bent{trunk.point * warp_frequency, trunk.dx * warp_frequency, trunk.dy * warp_frequency};
        const auto warp = [&](const uint lane) {
            const uint seed = branch(field.finish.seed, lane);
            const auto octave = [&](const float frequency) {
                const float4 slope = gradient_noise_slope(bent.point * frequency, seed);
                return float4(slope.xyz * (warp_frequency * frequency), slope.w);
            };
            return record.fiber_distortion * filtered_octaves(float4(0.0F), bent.footprint(), {2.0F, 0.55F, 2.2F}, octave);
        };
        const float4 tangential = record.fiber_distortion != 0.0F ? warp(1U) : float4(0.0F);
        const float4 vertical = record.fiber_distortion != 0.0F ? warp(2U) : float4(0.0F);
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
        const float2 growth_cycles = float2(6.0F, 6.0F * M_SQRT2_F);
        const float2 growth_angle = 2.0F * radius / growth_cycles;
        const float growth = metal::saturate(record.growth_variation) * 0.5F;
        const float ring = radius + growth * metal::dot(growth_cycles, metal::sinpi(growth_angle)) * (0.5F * M_1_PI_F);
        const float density = 1.0F + growth * metal::dot(metal::cospi(growth_angle), float2(1.0F));
        const float ring_span = density * (change + curvature);
        const float latewood = periodic_band(ring - 0.5F, metal::max(ring_span, 0.25F * metal::min(ring_fraction, 1.0F - ring_fraction)), ring_fraction);
        const float2 angular = float2(-radial_normal.y, radial_normal.x);
        const float ray_count = 48.0F;
        const float angle = metal::precise::atan2(radial.y, radial.x + float(radius == 0.0F));
        const float angular_scale = ray_count * (0.5F * M_1_PI_F);
        const float ray_span = (metal::abs(metal::dot(dx, angular)) + metal::abs(metal::dot(dy, angular)) + curvature) * angular_scale / metal::max(radius, bound + FLT_EPSILON);
        const float ray_share = metal::saturate(angular_scale * 0.08F / metal::max(radius, FLT_EPSILON));
        const float rays = record.ray_visibility * periodic_band(angle * angular_scale, ray_span, ray_share);
        const float vessel_pitch = 0.32F;
        const float2 vessel = radial / vessel_pitch;
        const float aperture = bound / vessel_pitch;
        const float2 vessel_radii = float2(0.07F, 0.22F) * (1.0F - 0.5F * latewood);
        const float vessel_density = 0.75F;
        const float vessel_mean = vessel_density * M_PI_F * uniform_mean_square(vessel_radii);
        const auto lumen = [&](const float2 cell, const float2 location) {
            const float4 mark = field.drawn(cell, 3U);
            const float r = metal::mix(vessel_radii.x, vessel_radii.y, mark.z);
            return mark.w < vessel_density ? disc_bowl(location - (0.25F + 0.5F * mark.xy), r, aperture).xy : float2(0.0F);
        };
        const float2 pores = disc_population(vessel, aperture, vessel_mean * float2(1.0F, 0.5F), lumen);
        const float3 fiber = safe_normalize(frame * metal::cross(across, up));
        const float board_tone = (draw.w - 0.5F) * (1.0F - float(shared));
        const float contrast = metal::saturate(latewood * record.contrast + 0.34F * rays + 0.16F * board_tone);
        const float4 wood = metal::mix(record.earlywood, record.latewood, contrast);
        const float4 patinated = metal::mix(wood, record.patina, metal::saturate(record.age * (0.3F + rays)));
        const float height = -0.19F * record.ring_spacing * (latewood + record.pore_depth * pores.y);
        return {patinated * float4(float3(1.0F - 0.17F * pores.x), 1.0F), float4(latewood, rays, pores.x, height), axial_moment((fiber * chart).xy), 1.0F};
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
        const float face = average_face.x * average_face.y;
        const float resolved = 1.0F - metal::smoothstep(0.5F, 1.0F, metal::max(span.x, span.y));
        const float late = metal::saturate(record.latewood_fraction);
        const float4 average_color = metal::mix(metal::mix(record.earlywood, record.latewood, metal::saturate(record.contrast * late)), record.patina, metal::saturate(0.3F * record.age));
        const Face average{average_color, float4(late, 0.0F, 0.0F, -0.19F * record.ring_spacing * late), axial_moment((along * chart).xy), 1.0F};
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
        const Face broad = resolved < 1.0F ? (shared ? stock(field, at, frame, chart, cell, true) : average) * (face * (1.0F - resolved)) : Face{};
        const Face sample = close + broad;
        const float seam = metal::saturate(1.0F - sample.coverage);
        const float4 details = sample.morphology;
        return field.built(sample.color + record.patina * seam, details.w - record.joint * seam, field.finish.roughness + 0.23F * details.x, float4(details.xyz, seam), sample.orientation);
    }
};

static inline auto material_orientation(const Timber, const float2 moment, const metal::float3x3) -> float2 { return moment; }

struct Fabric {
    shader_fabric record;

    auto crossing(const float2 cell) const -> float {
        const uint index = cell_index(cell.y, record.rows) * record.columns + cell_index(cell.x, record.columns);
        return float((record.warp_on_top[index / 32U] >> (index % 32U)) & 1U);
    }

    template <uint... Tap>
    auto crossing_average(const float2 cell, const float2 local, const float2 span, const float2 widths, const float2 cover, metal::integer_sequence<uint, Tap...>) const -> float2 {
        const float2 lower = local - 0.5F * span;
        const float2 upper = local + 0.5F * span;
        const auto intersect = [&](const float2 neighbor, const float2 extent) {
            const float2 interval = metal::max(0.0F, metal::min(upper, neighbor + extent) - metal::max(lower, neighbor - extent)) / span;
            return interval.x * interval.y;
        };
        const auto accumulate = [&](const uint index) {
            const float2 neighbor = float2(index % 3U, index / 3U) - 1.0F;
            const float area = intersect(neighbor, float2(0.5F));
            return area > 0.0F ? crossing(cell + neighbor) * float2(area, intersect(neighbor, 0.5F * widths)) : float2(0.0F);
        };
        const float2 area = (... + accumulate(Tap));
        return metal::saturate(float2(area.x, safe_div(area.y, cover.x * cover.y, area.x)));
    }

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 p = at.point.xy * record.threads;
        const float2 span = metal::max(planar_span(at) * record.threads, 0x1p-12F);
        const float2 local = metal::fract(p) - 0.5F;
        const float2 cell = metal::floor(p);
        const float2 widths = metal::select(float2(1.0F), metal::saturate(record.yarn_widths), record.yarn_widths > 0.0F);
        const float2 cover = periodic_band(local, span, widths);
        const float2 diameter = metal::clamp(2.0F * local / widths, -1.0F, 1.0F);
        constexpr float round_mean = M_PI_F / 4.0F;
        const auto roundness = [](const float2 axis) { return metal::fast::sqrt(metal::max(0.0F, 1.0F - axis * axis)); };
        const auto section = [&](const float2 t) {
            const float2 axis = metal::clamp((2.0F * t - 1.0F) / widths, -1.0F, 1.0F);
            return widths * (0.25F * (axis * roundness(axis) + metal::asin(axis)) + 0.5F * round_mean);
        };
        const float2 sections = safe_div(periodic_average(p, span, widths * round_mean, roundness(diameter), section), cover);
        const float span_max = metal::max(span.x, span.y);
        const float resolved = 1.0F - metal::smoothstep(0.5F, 2.0F, span_max);
        const float2 crossing_share = resolved > 0.0F ? crossing_average(cell, local, span, widths, cover, metal::make_integer_sequence<uint, 9>{}) : float2(record.warp_share);
        const float2 share = metal::mix(float2(record.warp_share), crossing_share, resolved);
        const float crimp = metal::saturate(record.crimp);
        const auto crimped = [&] {
            const float over = crossing(cell);
            const float2 adjacent(crossing(cell + float2(0.0F, metal::sign(local.y))), crossing(cell + float2(metal::sign(local.x), 0.0F)));
            const float2 bent = metal::mix(float2(over), adjacent, 0.5F - 0.5F * metal::cospi(metal::abs(local.yx)));
            return (2.0F * float2(bent.x, 1.0F - bent.y) - 1.0F) * (crimp * resolved);
        };
        const float2 profiles = sections * (1.0F + (resolved > 0.0F ? crimped() : float2(0.0F)));
        const float transition = metal::min(0.25F, 0.5F * span_max);
        const float separation = profiles.x - profiles.y;
        const float upper = metal::smoothstep(-transition, transition, separation + transition * (2.0F * share.y - 1.0F));
        const float warp_over = metal::mix(share.y, upper, detail_weight(span_max));
        const float2 visible = cover * (1.0F - cover.yx) + (cover.x * cover.y) * float2(warp_over, 1.0F - warp_over);
        const float coverage = visible.x + visible.y;
        const float2 weights = safe_div(visible, float2(coverage));
        const float2 slub_frequency(3.0F, 0.42F);
        const float2 slub(filtered_gradient(p * slub_frequency, metal::max(span.x * slub_frequency.x, span.y * slub_frequency.y), field.finish.seed),
            filtered_gradient(p * slub_frequency.yx, metal::max(span.x * slub_frequency.y, span.y * slub_frequency.x), branch(field.finish.seed, 1U)));
        const float spin_frequency = 0.775F + metal::abs(record.twist) * M_1_PI_F;
        const float2 spin_phase = spin_frequency * p.yx + metal::asin(diameter) * M_1_PI_F;
        const float2 spin_span = spin_frequency * span.yx + safe_div((2.0F * M_1_PI_F) * span, widths * roundness(diameter));
        const float2 spin = record.twist * metal::sinpi(2.0F * spin_phase) * (1.0F - metal::smoothstep(0.25F, 0.5F, spin_span));
        const float2 orientation = weights.x * axial_moment(bearing(spin.x).yx) + weights.y * axial_moment(bearing(spin.y));
        const float2 dyed = 1.0F + 0.06F * slub;
        const float2 colored = visible * float2(record.warp.a, record.weft.a);
        const float alpha = colored.x + colored.y;
        const float3 pigment = record.warp.rgb * (colored.x * dyed.x) + record.weft.rgb * (colored.y * dyed.y);
        const float4 color(safe_div(pigment, float3(alpha)), alpha);
        const float height = record.thread_height * metal::dot(visible, profiles * (1.0F + 0.09F * slub));
        const float2 across = record.thread_height * record.threads / widths;
        const float2 lost = metal::smoothstep(0.25F, 1.0F, span / widths);
        const float roughness = variance_roughness(field.finish.roughness, metal::dot(weights, (across * across) * lost));
        return field.built(color, height, roughness, float4(share.x, visible, metal::dot(weights, slub)), orientation, float(coverage > 0.0F));
    }
};

#endif
