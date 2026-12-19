#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/grains.h"

struct Band_profile {
    float radius;

    static auto primitive(const float t) -> float4 {
        const float q = t * t;
        return float4(t, t * (1.0F + q * (-2.0F / 3.0F + q / 5.0F)), q * (q - 2.0F), 16.0F * t * q * (1.0F / 3.0F + q * (-2.0F / 5.0F + q / 7.0F)));
    }

    static auto second(const float t) -> float4 {
        const float q = t * t;
        return float4(0.5F * q, q * (0.5F + q * (-1.0F / 6.0F + q / 30.0F)), t * q * (q / 5.0F - 2.0F / 3.0F), 16.0F * q * q * (1.0F / 12.0F + q * (-1.0F / 15.0F + q / 56.0F)));
    }

    auto operator()(const float phase, const float2 steps) const -> float4 {
        const float center = metal::fract(phase + 0.5F) - 0.5F;
        const float2 width = metal::abs(steps);
        const float narrow = metal::min(width.x, width.y);
        const float wide = metal::max(width.x, width.y);
        const float2 reach = 0.5F * float2(wide + narrow, wide - narrow);
        const float4 start = primitive(-1.0F);
        const float4 support = primitive(1.0F) - start;
        const float4 mean = radius * support;
        const auto first_residual = [&](const float x) {
            const float local = metal::fract(x + 0.5F) - 0.5F;
            const float t = metal::clamp(local / radius, -1.0F, 1.0F);
            return radius * (primitive(t) - start) - mean * (local + 0.5F);
        };
        const auto second_residual = [&](const float x) {
            const float local = metal::fract(x + 0.5F) - 0.5F;
            const float t = metal::clamp(local / radius, -1.0F, 1.0F);
            const float position = local + 0.5F;
            const float4 drift = float4(0.0F, 0.0F, 16.0F / 15.0F, 0.0F);
            const float4 integrated = radius * radius * (second(t) - second(-1.0F) - (t + 1.0F) * start) + metal::max(local - radius, 0.0F) * mean;
            return integrated - mean * (0.5F * position * position) - radius * radius * drift * position;
        };
        const auto sampled = [&] {
            const float t = metal::clamp(center / radius, -1.0F, 1.0F);
            const float q = 1.0F - t * t;
            const float slope = -4.0F * t * q;
            return float4(float(metal::abs(center) < radius), q * q, slope, slope * slope);
        };
        const auto integrated = [&] {
            const bool one_axis = narrow <= 0.002F * metal::min(wide, radius);
            const float4 moments =
                one_axis ? mean + (first_residual(center + 0.5F * wide) - first_residual(center - 0.5F * wide)) / wide
                         : mean + ((second_residual(center + reach.x) - second_residual(center + reach.y)) - (second_residual(center - reach.y) - second_residual(center - reach.x))) / (wide * narrow);
            return float4(metal::saturate(moments.xy), moments.z, metal::max(moments.w, 0.0F));
        };
        const auto interior = [&] {
            const float t = center / radius;
            const float q = t * t;
            const float2 w = width / radius;
            const float2 w2 = w * w;
            const float m2 = (w2.x + w2.y) / 12.0F;
            const float m4 = metal::dot(w2, w2) / 80.0F + w2.x * w2.y / 24.0F;
            const float m6 = metal::dot(w2 * w2, w2) / 448.0F + 0.1875F * w2.x * w2.y * m2;
            const float e2 = q + m2;
            const float e4 = q * (q + 6.0F * m2) + m4;
            const float e6 = q * (q * (q + 15.0F * m2) + 15.0F * m4) + m6;
            return float4(1.0F, 1.0F - 2.0F * e2 + e4, -4.0F * t * (1.0F - q - 3.0F * m2), 16.0F * (e2 - 2.0F * e4 + e6));
        };
        const float distance = metal::abs(center);
        const auto filtered = [&] { return distance + reach.x < radius ? interior() : distance - reach.x >= radius && distance + reach.x <= 1.0F - radius ? float4(0.0F) : integrated(); };
        return radius <= 0.0F ? float4(0.0F) : wide <= 0.002F * radius ? sampled() : filtered();
    }
};

static inline auto phase_roughness(const float binder, const float inclusion, const float fraction, const float variance) -> float {
    const float2 roughness(binder, inclusion);
    const float2 alpha = roughness * roughness;
    return metal::sqrt(metal::sqrt(metal::mix(alpha.x * alpha.x, alpha.y * alpha.y, fraction) + variance));
}

static inline auto footprint_half_plane(const float distance, const float2 steps) -> float {
    const float2 widths = metal::abs(steps);
    const float wide = metal::max(widths.x, widths.y);
    const float narrow = metal::min(widths.x, widths.y);
    const float edge = metal::abs(distance);
    const float reach = metal::max(0.0F, 0.5F * (wide + narrow) - edge);
    const float tail = 0.5F * reach * safe_div(reach, wide * narrow);
    const float covered = 0.5F - safe_div(edge, wide, 0.5F);
    const float outside = edge >= 0.5F * (wide - narrow) ? tail : covered;
    return wide > 0.0F ? distance <= 0.0F ? 1.0F - outside : outside : float(distance <= 0.0F);
}

struct Stone {
    shader_stone record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const auto rotation = [](const float2 angles) {
            const float2 strike = bearing(angles.x);
            const float2 dip = bearing(angles.y);
            return metal::float3x3(float3(strike * dip.x, dip.y), float3(-strike.y, strike.x, 0.0F), float3(-strike * dip.y, dip.x));
        };
        const auto frame = rotation(record.cut_angles);
        const float column = at.point.x / record.slab.x;
        const float cut = metal::floor(column);
        const float row = metal::floor(at.point.y / record.slab.y);
        const bool paired = record.bookmatched != 0U;
        const bool reverse = paired && metal::fract(0.5F * cut) > 0.0F;
        const float handedness = reverse ? -1.0F : 1.0F;
        const float offset = metal::fract(column);
        const float x = paired || record.cut_spacing > 0.0F ? record.slab.x * (reverse ? 1.0F - offset : offset) : at.point.x;
        const float3 sign(handedness, 1.0F, 1.0F);
        const float3 place(x, at.point.yz + float2(row, cut) * record.cut_spacing);
        const Surface_location stock{frame * place, frame * (at.dx * sign), frame * (at.dy * sign)};
        const float3 tangent_normal = surface_axes(stock)[2];
        const float3 normal = metal::any(tangent_normal != 0.0F) ? tangent_normal : frame[2];
        const uint seed = field.finish.seed;
        const float spacing = record.vein_scale;
        const Surface_location matrix{stock.point / spacing, stock.dx / spacing, stock.dy / spacing};
        const auto cloud = filtered_fbm(matrix, {2.0F, 0.54F, 2.0F}, branch(seed, 1U));
        const auto orientation = rotation(record.vein_angles);
        const auto fracture = [&](const float pitch, const float width, const float3 direction, const float taper, const uint stream) {
            const Surface_location scaled{stock.point / pitch, stock.dx / pitch, stock.dy / pitch};
            const float4 bend = filtered_octaves(float4(0.0F), scaled.footprint(), {2.0F, 0.48F, 2.0F}, [&](const float scale) {
                const float4 sample = gradient_noise_slope(scaled.point * scale, branch(seed, stream));
                return float4(sample.xyz * scale, sample.w);
            });
            const float phase = metal::dot(scaled.point, direction) + record.vein_bend * bend.w;
            const float3 gradient = (direction + record.vein_bend * bend.xyz) / pitch;
            const float gradient_length = metal::length(gradient);
            const float radius = metal::min(0.5F, 0.5F * width * gradient_length);
            const float4 core = Band_profile{radius}(phase, stock.differential(gradient));
            const float4 border = Band_profile{metal::min(0.5F, 2.0F * radius)}(phase, stock.differential(gradient));
            const float3 tangent = gradient - metal::dot(normal, gradient) * normal;
            const float slope_variance = 0.5F * metal::length_squared(tangent) * safe_div(metal::max(0.0F, core.w - core.z * core.z), radius * radius);
            const float fill = metal::mix(core.y, core.x, record.sharpness / (1.0F + record.sharpness));
            return taper * float4(fill, core.y, slope_variance, metal::max(0.0F, border.x - core.x));
        };
        const float width = record.vein_width;
        const float4 major = width > 0.0F ? fracture(spacing, width, orientation[0], 1.0F, 2U) : float4(0.0F);
        const float3 splay = safe_normalize(orientation[0] + 0.56F * orientation[1] + 0.2F * orientation[2]);
        const float reach = metal::saturate(0.45F + 1.5F * cloud.x);
        const float4 minor = width > 0.0F ? fracture(spacing * 0.39F, width * 0.32F, splay, reach * reach * (3.0F - 2.0F * reach), 3U) : float4(0.0F);
        const float veins = major.x + (1.0F - major.x) * minor.x;
        const float halo = (1.0F - veins) * metal::max(major.w, minor.w);
        const float mineral_scale = record.mineral_scale > 0.0F ? record.mineral_scale : 0.01F * spacing;
        const Surface_location grains{stock.point / mineral_scale, stock.dx / mineral_scale, stock.dy / mineral_scale};
        const float visible = detail_weight(grains.footprint());
        const auto crystal = [&] {
            const Noise_sample grain = edge_distance(grains.point, 0.62F, branch(seed, 4U));
            const float4 mark = white(grain.site, branch(seed, 5U));
            const float2 contact = float2(grain.value, 2.0F * mark.w - 1.0F);
            const float edge = metal::smoothstep(0.0F, 0.11F + 0.5F * grains.footprint(), contact.x);
            return float2(contact.y * edge, (edge - 1.0F) * (0.75F + 0.25F * contact.y));
        };
        const float2 mineral = visible > 0.0F && (record.mineral_contrast != 0.0F || record.mineral_relief != 0.0F) ? visible * crystal() : float2(0.0F);
        const float4 matrix_tone = metal::mix(record.ground, record.cloud, metal::saturate(0.5F + cloud.x + 0.45F * halo));
        const float4 ground = matrix_tone * float4(float3(1.0F + record.mineral_contrast * mineral.x), 1.0F);
        const float height = record.mineral_relief * mineral.y + record.vein_relief * (major.y + (1.0F - major.x) * minor.y);
        const float micro_slope = record.mineral_relief / mineral_scale;
        const float variance = record.vein_relief * record.vein_relief * (major.z + (1.0F - major.x) * minor.z) + (1.0F - visible * visible) * 4.0F * micro_slope * micro_slope;
        const float roughness = phase_roughness(field.finish.roughness, record.vein_roughness, veins, variance);
        const auto strike = [&](const float3 direction) {
            const float2 across = (metal::transpose(frame) * direction).xy * sign.xy;
            return axial_moment(safe_normalize(float2(-across.y, across.x)));
        };
        const float2 alignment = major.x * strike(orientation[0]) + (1.0F - major.x) * minor.x * strike(splay);
        return field.built(metal::mix(ground, record.vein, veins), height, roughness, float4(veins, cloud.x, major.x, minor.x), alignment);
    }
};

struct Packed_sections {
    float2 radii;
    float depth;

    auto placed(const float4 draw) const -> float3 {
        const float radius = metal::mix(radii.x, radii.y, draw.z);
        return float3(radius + (1.0F - 2.0F * radius) * draw.xy, radius);
    }

    auto average(const float occupied) const -> float3 {
        const float area = occupied * M_PI_F * uniform_mean_square(radii);
        const float variance = occupied * M_PI_F * depth * depth;
        return float3(area, 0.5F * depth * area, variance);
    }

    auto section(const float3 geometry, const float2 local, const float aperture) const -> float3 {
        const float slope = safe_div(depth, geometry.z);
        return disc_bowl(local - geometry.xy, geometry.z, aperture) * float3(1.0F, depth, slope * slope);
    }
};

struct Concrete {
    shader_concrete record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 point = at.point.xy;
        const float width = planar_width(at);
        const float aperture = width * metal::sqrt(M_1_PI_F);
        const float grain_pitch = record.aggregate_pitch > 0.0F ? record.aggregate_pitch : 0.45F * record.pore_pitch;
        const auto radii = [](const float2 authored, const float pitch, const float2 fallback) { return metal::any(authored > 0.0F) ? metal::min(authored / pitch, 0.5F) : fallback; };
        const Packed_sections grain{radii(record.aggregate_sizes, grain_pitch, float2(0.19F, 0.43F)), record.aggregate_relief / grain_pitch};
        const Packed_sections pore{radii(record.pore_sizes, record.pore_pitch, float2(0.06F, 0.19F)), record.pore_depth / record.pore_pitch};
        const float3 mean_grain = grain.average(record.aggregate_exposure);
        const float grain_aperture = aperture / grain_pitch;
        const auto grain_draw = [&](const float2 cell) { return field.drawn(cell, 9U); };
        const auto occupied = [&](const float4 draw) { return draw.w < record.aggregate_exposure; };
        const auto aggregate = [&](const float2 id, const float2 local) {
            const float4 draw = grain_draw(id);
            const float3 section = occupied(draw) ? grain.section(grain.placed(draw), local, grain_aperture) : float3(0.0F);
            const float tone = section.x > 0.0F ? 2.0F * field.drawn(id, 11U).x - 1.0F : 0.0F;
            return float4(section, section.x * tone);
        };
        const float4 chips = record.aggregate_exposure > 0.0F ? disc_population(point / grain_pitch, grain_aperture, float4(mean_grain, 0.0F), aggregate) : float4(0.0F);
        const auto in_aggregate = [&](const float2 site) {
            const float2 cell = metal::floor(site);
            const float4 draw = grain_draw(cell);
            const float3 section = grain.placed(draw);
            return occupied(draw) && metal::distance_squared(site - cell, section.xy) < section.z * section.z;
        };
        const float density = record.pore_density;
        const float susceptibility = density * (1.0F - density);
        const float pore_aperture = aperture / record.pore_pitch;
        const auto air_void = [&](const float2 id, const float2 local) {
            const float4 draw = field.drawn(id, 7U);
            const float3 geometry = pore.placed(draw);
            const float reach = geometry.z + pore_aperture;
            const auto open = [&] {
                const float2 site = (id + geometry.xy) * (record.pore_pitch / grain_pitch);
                const float paste = mean_grain.x - float(in_aggregate(site));
                const float chance = metal::fma(paste, susceptibility, density);
                return draw.w < chance ? pore.section(geometry, local, pore_aperture) : float3(0.0F);
            };
            return draw.w < density + susceptibility * mean_grain.x && metal::distance_squared(local, geometry.xy) < reach * reach ? open() : float3(0.0F);
        };
        const float3 porosity = density > 0.0F ? disc_population(point / record.pore_pitch, pore_aperture, pore.average(density), air_void) : float3(0.0F);
        const float2 panel = point / record.panel;
        const auto tie_holes = [&] {
            const float radius = record.tie_radius;
            const float2 pitch = record.panel / record.ties;
            const float2 half_pitch = 0.5F * pitch;
            const float2 normalized = metal::min(half_pitch / radius, 1.0F);
            const float2 root = metal::sqrt(1.0F - normalized * normalized);
            const float2 angles = metal::acos(normalized);
            const float2 area_caps = angles - normalized * root;
            const float2 radial_caps = 0.5F * angles - normalized * root * (1.0F + 2.0F * normalized * normalized) / 6.0F;
            const float scale = (radius / pitch.x) * (radius / pitch.y);
            const float area = (M_PI_F - 2.0F * (area_caps.x + area_caps.y)) * scale;
            const float radial = (0.5F * M_PI_F - 2.0F * (radial_caps.x + radial_caps.y)) * scale;
            const float box = metal::length_squared(half_pitch / radius) / 3.0F;
            const float3 average = radius < metal::length(half_pitch) ? float3(area, area - radial, 2.0F * radial) : float3(1.0F, 1.0F - box, 2.0F * box);
            const float2 site = metal::fract(panel) * record.ties;
            const float scaled = aperture / metal::min(pitch.x, pitch.y);
            const auto hole = [&](const float2, const float2 local) { return disc_bowl((local - 0.5F) * pitch, radius, aperture); };
            const auto merged = [&] {
                const float visible = detail_weight(width / metal::min(pitch.x, pitch.y));
                return visible > 0.0F ? metal::mix(average, hole(float2(0.0F), metal::fract(site)), visible) : average;
            };
            return radius <= metal::min(half_pitch.x, half_pitch.y) ? disc_population(site, scaled, average, hole) : merged();
        };
        const float3 tie = record.tie_radius > 0.0F && metal::all(record.ties > 0.0F) ? tie_holes() : float3(0.0F);
        const auto joint_band = [&](const float position, const float2 step, const float pitch) { return Band_profile{metal::min(record.joint_width / pitch, 0.5F)}(position, step / pitch); };
        const float4 joint_x = joint_band(panel.x, float2(at.dx.x, at.dy.x), record.panel.x);
        const float4 joint_y = joint_band(panel.y, float2(at.dx.y, at.dy.y), record.panel.y);
        const float joint = joint_x.x + (1.0F - joint_x.x) * joint_y.x;
        const float joint_height = joint_x.y + (1.0F - joint_x.y) * joint_y.y;
        const auto projected_variance = [](const float4 profile, const float slope) { return 0.5F * slope * slope * metal::max(0.0F, profile.w - profile.z * profile.z); };
        const float joint_slope = safe_div(record.joint_depth, record.joint_width);
        const float joint_variance = projected_variance(joint_x, joint_slope) + projected_variance(joint_y, joint_slope);
        const float2 board_direction = bearing(record.board_angle);
        const auto board = metal::transpose(rotation(board_direction));
        const float2 board_point = board * point / record.board_width;
        const float2 board_dx = board * at.dx.xy / record.board_width;
        const float2 board_dy = board * at.dy.xy / record.board_width;
        const auto imprint = [&] {
            const float2 stretch(0.35F, 2.4F);
            const Surface_location wood{float3(board_point * stretch, 0.0F), float3(board_dx * stretch, 0.0F), float3(board_dy * stretch, 0.0F)};
            return filtered_fbm(wood, {1.0F, 0.55F, 2.1F}, branch(field.finish.seed, 10U));
        };
        const float3 wood = record.board_relief > 0.0F ? imprint() : float3(0.0F);
        const float3 board_phase = float3(board_point.y, board_dx.y, board_dy.y) + 0.08F * wood;
        constexpr float board_bevel = 0.032F;
        const float4 boardline = record.board_relief > 0.0F ? Band_profile{board_bevel}(board_phase.x, board_phase.yz) : float4(0.0F);
        const float2 flow = bearing(record.stain_angle);
        const float stain_scale = record.stain_scale > 0.0F ? record.stain_scale : metal::sqrt(record.panel.x * record.panel.y);
        const auto runoff = metal::transpose(rotation(flow));
        const auto streak = [&](const float2 p) { return float3((runoff * p) * (float2(0.12F, 2.2F) / stain_scale), 0.0F); };
        const Surface_location stain_site{streak(point), streak(at.dx.xy), streak(at.dy.xy)};
        const float stain = metal::saturate(0.5F + 1.25F * filtered_fbm(stain_site, {2.0F, 0.57F, 2.11F}, branch(field.finish.seed, 8U)).x);
        const float recess = 1.0F - (1.0F - 0.62F * tie.x) * (1.0F - 0.52F * joint) * (1.0F - 0.35F * porosity.x) * (1.0F - 0.18F * boardline.y);
        const float4 paste = metal::mix(record.base, record.stain, stain * record.stain_strength);
        const float4 tint = paste * float4(float3(1.0F + 0.13F * chips.w + 0.04F * wood.x), 1.0F);
        const float height =
            grain_pitch * (chips.y - mean_grain.y) - record.pore_pitch * porosity.y - record.tie_depth * tie.y - record.joint_depth * joint_height + record.board_relief * (wood.x - boardline.y);
        const float tie_slope = safe_div(record.tie_depth, record.tie_radius);
        const float board_slope = record.board_relief / (board_bevel * record.board_width);
        const float variance = chips.z + porosity.z + tie_slope * tie_slope * tie.z + joint_variance + projected_variance(boardline, board_slope);
        const float roughness = phase_roughness(field.finish.roughness, record.aggregate_roughness, metal::saturate(chips.x), variance);
        return field.built(metal::mix(tint, record.recess, recess), height, roughness, float4(stain, porosity.x, tie.x, joint), axial_moment(flow), record.stain_strength);
    }
};

struct Chip_moments {
    float3 color;
    float area;
    float coarse;
    float height;
    float variance;

    auto operator+(const Chip_moments other) const -> Chip_moments { return {color + other.color, area + other.area, coarse + other.coarse, height + other.height, variance + other.variance}; }

    auto operator*(const float weight) const -> Chip_moments { return {color * weight, area * weight, coarse * weight, height * weight, variance * weight}; }
};

struct Terrazzo {
    shader_terrazzo record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const auto packed = [&] {
            const device float4* const palette = field.items<float4>();
            const float density = record.density;
            const float bevel = (1.0F - density) * metal::mix(0.82F, 0.22F, record.angularity);
            const float radius = metal::sqrt(density / (4.0F - 2.0F * bevel * bevel));
            const float span = radius * 2.0F;
            const float pitch = record.largest_chip / span;
            const float width = planar_width(at);
            const float ratio = record.largest_chip / record.smallest_chip;
            const float mid = metal::max(1.0F, metal::floor(metal::sqrt(ratio)));
            const float fine = metal::max(1.0F, metal::floor(ratio / mid));
            const float partition = mid * fine;
            const float grade = record.grading;
            const float fine_weight = fine > 1.0F ? (1.0F - grade) * (1.0F - grade) : 0.0F;
            const float coarse_weight = mid <= 1.0F ? 1.0F - fine_weight : grade * grade;
            const float middle_weight = 1.0F - coarse_weight - fine_weight;
            const float middle_occupation = safe_div(middle_weight, 1.0F - coarse_weight);
            const float height = record.chip_relief * (1.0F - 0.65F * record.wear);
            const float root_slope = height / (0.5F * record.largest_chip);
            const auto expected = [&](const float3 color, const float coarse, const float inverse_square) {
                return Chip_moments{color * density, density, density * coarse, 0.5F * height * density, density * root_slope * root_slope * inverse_square};
            };
            const auto palette_average = [&] { return fold(0U, record.chips, 1U, float3(0.0F), [&](const uint index, const float3 sum) { return sum + palette[index].rgb; }) / float(record.chips); };
            const float visible = detail_weight(width / pitch);
            const float finest = width * partition / pitch;
            const float3 palette_mean = detail_weight(finest) < 1.0F ? palette_average() : float3(0.0F);
            const auto resolved = [&] {
                const float2 dx = at.dx.xy / pitch;
                const float2 dy = at.dy.xy / pitch;
                const auto sample = [&](const float2 point, const float coverage_scale) {
                    const float2 root = metal::floor(point);
                    const float2 within = point - root;
                    const bool large = field.drawn(root, 3U).x < coarse_weight;
                    const float2 middle = metal::floor(within * mid);
                    const bool medium = field.drawn(root * mid + middle, 4U).x < middle_occupation;
                    const float division = large ? 1.0F : medium ? mid : partition;
                    const uint stream = large ? 5U : medium ? 6U : 7U;
                    const float local_width = width * division / pitch;
                    const float detail = detail_weight(local_width);
                    const auto chip = [&] {
                        const float2 id = root * division + metal::floor(within * division);
                        const float4 draw = field.drawn(id, stream);
                        const float4 marks = field.drawn(id, stream + 3U);
                        const float aspect = metal::mix(1.0F, metal::min(1.55F, 0.5F / radius), draw.z);
                        const float2 extent = radius * float2(aspect, 1.0F / aspect);
                        const float turn = (2.0F * draw.w - 1.0F) * metal::asin(metal::saturate((0.5F - extent.x) / extent.x));
                        const auto frame = rotation(turn);
                        const float2 bounds = metal::abs(frame[0]) * extent.x + metal::abs(frame[1]) * extent.y;
                        const float2 local = metal::fract(within * division) - 0.5F - (2.0F * draw.xy - 1.0F) * (0.5F - bounds);
                        const float2 chip_point = metal::transpose(frame) * local;
                        const float2 across = metal::abs(chip_point) / extent;
                        const float diagonal = (across.x + across.y) / (2.0F - bevel);
                        const float gauge = metal::max3(across.x, across.y, diagonal);
                        const float2 side = metal::copysign(float2(1.0F), chip_point) / extent;
                        const float2 axis = metal::select(float2(0.0F), side, across == gauge);
                        const float2 gradient = frame * (diagonal == gauge ? side / (2.0F - bevel) : axis);
                        const float2 steps = division * coverage_scale * float2(metal::dot(gradient, dx), metal::dot(gradient, dy));
                        const float area = footprint_half_plane(gauge - 1.0F, steps);
                        const auto interior = [&] {
                            const uint index = metal::min(uint(marks.x * float(record.chips)), record.chips - 1U);
                            const float scatter = filtered_gradient(local * 8.0F + 9.0F * marks.yz, local_width * 8.0F, branch(field.finish.seed, stream));
                            const float tint = 1.0F + 0.16F * (2.0F * marks.w - 1.0F) + record.wear * 0.13F * scatter;
                            const float relief = height * metal::saturate(1.0F - gauge * gauge);
                            const float slope = height * metal::min(gauge, 1.0F) * division / pitch;
                            const float variance = 2.0F * slope * slope * metal::length_squared(gradient) * area * (1.0F - area);
                            return Chip_moments{area * tint * palette[index].rgb, area, area * float(large), area * relief, variance};
                        };
                        return area > 0.0F ? interior() : Chip_moments{};
                    };
                    const auto average = [&] { return expected(palette_mean, float(large), division * division); };
                    return detail >= 1.0F ? chip() : detail > 0.0F ? chip() * detail + average() * (1.0F - detail) : average();
                };
                const float2 point = at.point.xy / pitch;
                const auto quadrature = [&] {
                    constexpr float offset = 0.2886751345948129F;
                    const float2 first = offset * (dx + dy);
                    const float2 second = offset * (dx - dy);
                    return (sample(point + first, 0.5F) + sample(point - first, 0.5F) + sample(point + second, 0.5F) + sample(point - second, 0.5F)) * 0.25F;
                };
                return finest > 0.17F * span ? quadrature() : sample(point, 1.0F);
            };
            const auto average = [&] { return expected(palette_mean, coarse_weight, coarse_weight + middle_weight * mid * mid + fine_weight * partition * partition); };
            return visible >= 1.0F ? resolved() : visible > 0.0F ? resolved() * visible + average() * (1.0F - visible) : average();
        };
        const Chip_moments chips = record.density > 0.0F && record.chips > 0U ? packed() : Chip_moments{};
        const float binder = 1.0F - chips.area;
        const float4 color(chips.color + record.binder.rgb * binder, record.binder.a);
        const float roughness = phase_roughness(field.finish.roughness, record.chip_roughness, chips.area, chips.variance);
        return field.built(color, chips.height, roughness, float4(chips.area, chips.coarse, chips.area - chips.coarse, binder), float2(0.0F));
    }
};

#endif
