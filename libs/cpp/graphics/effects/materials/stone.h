#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/profiles.h"

struct Stone {
    shader_stone record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const auto orientation = [](const float2 angles) {
            const auto strike = rotation(angles.x);
            const float2 dip = bearing(angles.y);
            return metal::float3x3(float3(strike[0] * dip.x, dip.y), float3(strike[1], 0.0F), float3(-strike[0] * dip.y, dip.x));
        };
        const auto frame = orientation(record.cut_angles);
        const float2 panel = at.point.xy / record.slab;
        const float2 cut = metal::floor(panel);
        const bool paired = record.bookmatched != 0U;
        const float reflection = metal::select(1.0F, -1.0F, paired && metal::fract(0.5F * cut.x) > 0.0F);
        const float3 sign(reflection, 1.0F, 1.0F);
        const float crosscut = record.slab.x * (0.5F + reflection * (metal::fract(panel.x) - 0.5F));
        const float x = metal::select(at.point.x, crosscut, paired);
        const Surface_location stock{frame * float3(x, at.point.yz + cut.yx * record.cut_spacing), frame * (at.dx * sign), frame * (at.dy * sign)};
        const auto tangents = surface_axes(stock);
        const auto chart = metal::any(tangents[2] != 0.0F) ? tangents : frame;
        const auto fabric = orientation(record.vein_angles);
        const float pitch = record.vein_scale;
        const auto scale = [&](const float length) { return Surface_location{stock.point / length, stock.dx / length, stock.dy / length}; };
        const auto matrix = scale(pitch);
        const metal::float3x3 texture(fabric[0], 0.5F * fabric[1], 0.5F * fabric[2]);
        const auto fabric_space = metal::transpose(texture);
        const Surface_location bedding{fabric_space * matrix.point, fabric_space * matrix.dx, fabric_space * matrix.dy};
        const uint seed = field.finish.seed;
        const float cloud = filtered_fbm(bedding.point, bedding.footprint(), {2.0F, 0.54F, 2.0F}, branch(seed, 1U));
        const float4 fold = record.vein_bend != 0.0F && record.vein_width > 0.0F ? filtered_octaves(float4(0.0F),
                                                                                       bedding.footprint(),
                                                                                       {2.0F, 0.48F, 3.0F},
                                                                                       [&](const float frequency) {
                                                                                           const float4 sample = gradient_noise_slope(bedding.point * frequency, branch(seed, 2U));
                                                                                           return float4(texture * (sample.xyz * frequency), sample.w);
                                                                                       })
                                                                                       * record.vein_bend
                                                                                 : float4(0.0F);

        struct Fracture {
            float coverage;
            float relief;
            float variance;
            float halo;
            float2 direction;
        };

        const auto fracture = [&](const float3 direction, const float spacing, const float width) -> Fracture {
            const float3 gradient = (direction + fold.xyz) / spacing;
            const float radius = metal::min(0.5F, 0.5F * width * metal::length(gradient) / pitch);
            const float phase = (metal::dot(matrix.point, direction) + fold.w) / spacing;
            const float2 steps = matrix.differential(gradient);
            const float4 core = Band_profile{radius}(phase, steps);
            const float halo = Band_profile{metal::min(0.5F, 2.0F * radius)}(phase, steps).x - core.x;
            const float2 across = (metal::transpose(chart) * gradient).xy / pitch;
            const float slope = safe_div(metal::length_squared(across), 2.0F * radius * radius);
            const float coverage = metal::mix(core.y, core.x, record.sharpness / (1.0F + record.sharpness));
            return {coverage, core.y, slope * metal::max(0.0F, core.w - core.z * core.z), metal::max(0.0F, halo), axial_moment(safe_normalize(float2(-across.y, across.x)))};
        };
        const auto major = record.vein_width > 0.0F ? fracture(fabric[0], 1.0F, record.vein_width) : Fracture{};
        const float reach = metal::smoothstep(-0.33F, 0.33F, cloud);
        const auto minor = record.vein_width > 0.0F && reach > 0.0F ? fracture(safe_normalize(fabric[0] + 0.56F * fabric[1] + 0.2F * fabric[2]), 0.39F, 0.32F * record.vein_width * reach) : Fracture{};
        const float2 coverage(major.coverage, (1.0F - major.coverage) * minor.coverage);
        const float veins = coverage.x + coverage.y;
        const float contact = (1.0F - veins) * metal::max(major.halo, minor.halo);
        const float mineral_scale = record.mineral_scale > 0.0F ? record.mineral_scale : 0.01F * pitch;
        const auto grains = scale(mineral_scale);
        const float visible = detail_weight(grains.footprint());
        const float micro_slope = record.mineral_relief / mineral_scale;
        constexpr float boundary = 0.13F;
        const float4 crystal_mean = boundary * (Band_profile::primitive(1.0F) - Band_profile::primitive(-1.0F));
        const auto crystal = [&] {
            return cell_ranked(grains.point, 2.0F, 0.82F, branch(seed, 3U), [&](const Noise_sample first, const Noise_sample next) {
                const float3 gradient = (2.0F / 3.0F) * (first.site - next.site).xyz;
                const float phase = (next.value - first.value) * (next.value + first.value);
                const float2 steps = grains.differential(gradient);
                const float4 edge = Band_profile{boundary}(metal::min(phase, 0.5F), steps);
                const auto tone = [&](const Noise_sample grain) { return 2.0F * white(grain.site, branch(seed, 4U)).w - 1.0F; };
                const float area = footprint_half_plane(phase, steps);
                const float mark = (1.0F - area) * tone(first) + (area > 0.0F ? area * tone(next) : 0.0F);
                const float tangent = metal::length_squared((metal::transpose(chart) * gradient).xy);
                const float variance = 0.5F * tangent * metal::max(0.0F, edge.w - edge.z * edge.z) / (boundary * boundary);
                const float tint = mark * (1.0F - edge.y);
                return float3(tint, tint - 0.5F * (edge.y - crystal_mean.y), variance * (mark + 0.5F) * (mark + 0.5F));
            });
        };
        const float3 mineral = visible > 0.0F && (record.mineral_contrast != 0.0F || record.mineral_relief != 0.0F) ? crystal() : float3(0.0F);
        const float trans = 1.0F - veins;
        const float4 matrix_tone = metal::mix(premultiply(record.ground), premultiply(record.cloud), metal::saturate(0.5F + cloud + 0.45F * contact));
        const float4 ground = matrix_tone * float4(float3(metal::max(0.0F, 1.0F + record.mineral_contrast * visible * mineral.x)), 1.0F);
        const float4 pigment = ground * trans + premultiply(record.vein, veins);
        const float relief = major.relief + (1.0F - major.relief) * minor.relief;
        const float2 exposed = 1.0F - float2(minor.relief, major.relief);
        const float crystal_spread = (7.0F / 81.0F) * crystal_mean.w / (boundary * boundary);
        const float variance = record.vein_relief * record.vein_relief * metal::dot(exposed * exposed, float2(major.variance, minor.variance))
                               + trans * micro_slope * micro_slope * metal::mix(crystal_spread, mineral.z, visible * visible);
        const float roughness = phase_roughness(field.finish.roughness, record.vein_roughness, veins + 0.25F * contact, variance);
        const float height = trans * visible * record.mineral_relief * mineral.y + record.vein_relief * relief;
        return field.built(unpremultiply(pigment), height, roughness, float4(veins, cloud, major.coverage, minor.coverage), coverage.x * major.direction + coverage.y * minor.direction);
    }
};

static inline auto material_orientation(const Stone, const float2 moment, const metal::float3x3) -> float2 { return moment; }

struct Terrazzo {
    shader_terrazzo record;

    struct Chip_moments {
        float4 pigment;
        float2 coverage;
        float height;
        float2 slope;
        float energy;

        auto operator+(const Chip_moments other) const -> Chip_moments {
            return {pigment + other.pigment, coverage + other.coverage, height + other.height, slope + other.slope, energy + other.energy};
        }

        auto operator*(const float weight) const -> Chip_moments { return {pigment * weight, coverage * weight, height * weight, slope * weight, energy * weight}; }
    };

    static auto section_area(const float2 point, const float2 edges, const float2 dx, const float2 dy) -> float {
        const auto project = [](const float2 value) { return float4(value, value.x + value.y, value.x - value.y); };
        const float4 center = project(point);
        const float4 u = project(dx);
        const float4 v = project(dy);
        const float4 span = 0.5F * (metal::abs(u) + metal::abs(v));
        const float4 limits(1.0F, 1.0F, 2.0F - edges);
        const float4 margin = metal::abs(center) - limits;
        const float4 reached = margin + span;
        const float furthest = metal::max(metal::max(reached.x, reached.y), metal::max(reached.z, reached.w));
        const uint side = metal::max3(uint(reached.y == furthest), 2U * uint(reached.z == furthest), 3U * uint(reached.w == furthest));
        const float plane = footprint_half_plane(margin[side], float2(u[side], v[side]));
        const float faces = metal::dot(float4(reached > 0.0F) + float4(span - metal::abs(center) > limits), float4(1.0F));
        const auto cross = [](const float2 a, const float2 b) { return a.x * b.y - a.y * b.x; };
        const float determinant = cross(dx, dy);
        const auto integral = [&] {
            const auto uv = [&](const float2 corner) { return float2(cross(corner - point, dy), cross(dx, corner - point)) / determinant; };
            const float a = 1.0F - edges.x;
            const float b = 1.0F - edges.y;
            const metal::array<float2, 8> polygon{float2(-a, -1.0F), float2(b, -1.0F), float2(1.0F, -b), float2(1.0F, a), float2(a, 1.0F), float2(-b, 1.0F), float2(-1.0F, b), float2(-1.0F, -a)};
            const auto edge = [&](const uint i, const float sum) {
                const float2 start = uv(polygon[i]);
                const float2 delta = uv(polygon[(i + 1U) % 8U]) - start;
                const float2 time = metal::saturate(safe_div(float2(-0.5F, 0.5F) - start.y, float2(delta.y)));
                const float2 x = start.x + delta.x * time + 0.5F;
                const float2 ends(metal::min(x.x, x.y), metal::max(x.x, x.y));
                const float2 inside = metal::saturate(ends);
                const float length = ends.y - ends.x;
                const float ramp = 0.5F * (inside.x + inside.y) * (inside.y - inside.x);
                const float cap = metal::clamp(ends.y - 1.0F, 0.0F, length);
                return sum + delta.y * metal::abs(time.y - time.x) * safe_div(ramp + cap, length, inside.x);
            };
            return metal::saturate(metal::abs(fold(0U, 8U, 1U, 0.0F, edge)));
        };
        const auto segment = [&] {
            const float2 size(metal::length_squared(dx), metal::length_squared(dy));
            const float4 axis = metal::select(u, v, size.y > size.x);
            const float4 a = safe_div(-limits - center, axis, float4(-INFINITY));
            const float4 b = safe_div(limits - center, axis, float4(INFINITY));
            const float4 low = metal::min(a, b);
            const float4 high = metal::max(a, b);
            const float2 steps(1.0F, safe_div(metal::dot(dx, dy), metal::max(size.x, size.y)));
            const float entry = metal::max(metal::max(low.x, low.y), metal::max(low.z, low.w));
            const float exit = metal::min(metal::min(high.x, high.y), metal::min(high.z, high.w));
            return metal::any((axis == 0.0F) & (margin > 0.0F)) ? 0.0F : metal::max(0.0F, footprint_half_plane(-exit, steps) - footprint_half_plane(-entry, steps));
        };
        const auto clipped = [&] { return metal::abs(determinant) > FLT_EPSILON * metal::length(dx) * metal::length(dy) ? integral() : segment(); };
        return plane > 0.0F && faces > 1.0F ? clipped() : plane;
    }

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const auto packed = [&] {
            const device float4* const palette = field.items<float4>();
            const float density = record.density;
            const float bevel = (1.0F - density) * metal::mix(0.82F, 0.22F, record.angularity);
            const float radius = metal::sqrt(density / (4.0F - 2.0F * bevel * bevel));
            const float pitch = record.largest_chip / (2.0F * radius);
            const float width = planar_width(at) / pitch;
            const float ratio = record.largest_chip / record.smallest_chip;
            const float middle = metal::floor(metal::sqrt(ratio));
            const float fine = middle * metal::floor(ratio / middle);
            const float grade = metal::saturate(record.grading);
            const float fine_share = float(fine > middle) * (1.0F - grade) * (1.0F - grade);
            const float coarse_share = metal::select(grade * grade, 1.0F - fine_share, middle == 1.0F);
            const float mid_share = 1.0F - coarse_share - fine_share;
            const float mid_chance = safe_div(mid_share, 1.0F - coarse_share);
            const float wear = 1.0F - record.wear;
            const float height = record.chip_relief * wear * wear;
            const float slope = height / (0.5F * record.largest_chip);
            const float4 mean = detail_weight(width * fine) < 1.0F ? fold(
                                                                         0U, record.chips, 1U, float4(0.0F), [&](const uint index, const float4 sum) { return sum + premultiply(palette[index]); })
                                                                         / float(record.chips)
                                                                   : float4(0.0F);
            const auto expected = [&](const float coarse, const float inverse_square) -> Chip_moments {
                return {density * mean, density * float2(1.0F, coarse), density * height * (8.0F / 15.0F), float2(0.0F), density * mean.a * slope * slope * (4.0F / 3.0F) * inverse_square};
            };
            const float2 dx = at.dx.xy / pitch;
            const float2 dy = at.dy.xy / pitch;
            struct Allotment {
                float2 cell;
                float division;
                uint stream;
            };
            const auto allotment = [&](const float2 point) {
                const float2 root = metal::floor(point);
                const float2 within = point - root;
                const bool large = field.drawn(root, 3U).x < coarse_share;
                const bool medium = !large && field.drawn(root * middle + metal::floor(within * middle), 4U).x < mid_chance;
                const float division = metal::select(metal::select(fine, middle, medium), 1.0F, large);
                return Allotment{root * division + metal::floor(within * division), division, 5U + uint(!large) + uint(!large && !medium)};
            };
            const auto sample = [&](const Allotment owns, const float2 point, const float footprint) {
                const float large = float(owns.stream == 5U);
                const float visible = detail_weight(width * footprint * owns.division);
                const auto chip = [&]() -> Chip_moments {
                    const float4 place = field.drawn(owns.cell, owns.stream);
                    const float4 mineral = field.drawn(owns.cell, owns.stream + 3U);
                    const float aspect = metal::mix(1.0F, metal::min(1.55F, 0.5F / radius), place.z);
                    const float2 extent = radius * float2(aspect, 1.0F / aspect);
                    const float turn = (2.0F * place.w - 1.0F) * metal::asin(metal::saturate((0.5F - extent.x) / extent.x));
                    const auto frame = rotation(turn);
                    const float2 bounds = metal::abs(frame[0]) * extent.x + metal::abs(frame[1]) * extent.y;
                    const float2 local = point * owns.division - owns.cell - 0.5F - (2.0F * place.xy - 1.0F) * (0.5F - bounds);
                    const auto chip_space = metal::transpose(frame);
                    const float2 normalized = (chip_space * local) / extent;
                    const float2 across = metal::abs(normalized);
                    const float angle = (2.0F * mineral.y - 1.0F) * (1.0F - bevel) * 0.5F;
                    const float2 turn_edges = bearing(angle);
                    const float2 edges = bevel * (turn_edges.x + turn_edges.y * float2(1.0F, -1.0F));
                    const float corner = metal::select(edges.x, edges.y, (normalized.x >= 0.0F) != (normalized.y >= 0.0F));
                    const float diagonal = (across.x + across.y) / (2.0F - corner);
                    const float gauge = metal::max3(across.x, across.y, diagonal);
                    const float2 side = metal::copysign(float2(1.0F), normalized) / extent;
                    const float2 axis = metal::select(float2(0.0F), side, across == gauge);
                    const float2 gradient = frame * metal::select(axis, side / (2.0F - corner), diagonal == gauge);
                    const float aperture = owns.division * footprint;
                    const float area = section_area(normalized, edges, aperture * (chip_space * dx) / extent, aperture * (chip_space * dy) / extent);
                    const auto interior = [&] {
                        const uint index = metal::min(uint(mineral.x * float(record.chips)), record.chips - 1U);
                        const float scatter = filtered_gradient(local * 8.0F + 9.0F * mineral.yz, width * footprint * owns.division * 8.0F, branch(field.finish.seed, owns.stream));
                        const float tint = 1.0F + 0.16F * (2.0F * mineral.w - 1.0F) + 0.13F * wear * scatter;
                        const float g = metal::min(gauge, 1.0F);
                        const float square = g * g;
                        const float inset = 1.0F - square * square;
                        const float2 normal = -8.0F * height * square * g * inset * (owns.division / pitch) * gradient;
                        const float4 pigment = premultiply(palette[index] * float4(float3(tint), 1.0F), area);
                        return Chip_moments{pigment, area * float2(1.0F, large), area * height * inset * inset, pigment.a * normal, 0.5F * pigment.a * metal::length_squared(normal)};
                    };
                    return area > 0.0F ? interior() : Chip_moments{};
                };
                const Chip_moments detail = visible > 0.0F ? chip() * visible : Chip_moments{};
                return detail + expected(large, owns.division * owns.division) * (1.0F - visible);
            };
            const float2 point = at.point.xy / pitch;
            const float visible = detail_weight(width);
            const auto resolved = [&] {
                const auto quadrature = [&] {
                    const float2 a = 0.25F * (dx + dy);
                    const float2 b = 0.25F * (dx - dy);
                    const auto tap = [&](const float2 p) { return sample(allotment(p), p, 0.5F); };
                    return (tap(point + a) + tap(point - a) + tap(point + b) + tap(point - b)) * 0.25F;
                };
                const auto gathered = [&] {
                    const float2 reach = 0.5F * (metal::abs(dx) + metal::abs(dy));
                    const float2 first = metal::floor((point - reach) * fine);
                    const float2 last = metal::floor((point + reach) * fine);
                    const auto tap = [&](const float2 cell) {
                        const auto owns = allotment((cell + 0.5F) / fine);
                        const float2 start = metal::max(first, owns.cell * (fine / owns.division));
                        return metal::all(cell == start) ? sample(owns, point, 1.0F) : Chip_moments{};
                    };
                    return tap(first) + (last.x > first.x ? tap(float2(last.x, first.y)) : Chip_moments{}) + (last.y > first.y ? tap(float2(first.x, last.y)) : Chip_moments{})
                           + (metal::all(last > first) ? tap(last) : Chip_moments{});
                };
                return width * fine > 0.34F * radius ? quadrature() : gathered();
            };
            const auto detail = visible > 0.0F ? resolved() * visible : Chip_moments{};
            return detail + expected(coarse_share, coarse_share + mid_share * middle * middle + fine_share * fine * fine) * (1.0F - visible);
        };
        const auto chips = record.density > 0.0F && record.chips > 0U ? packed() : Chip_moments{};
        const float coverage = metal::saturate(chips.coverage.x);
        const float coarse = metal::min(coverage, chips.coverage.y);
        const float4 pigment = chips.pigment + premultiply(record.binder, 1.0F - coverage);
        const float2 slope = safe_div(chips.slope, float2(pigment.a));
        const float variance = metal::max(0.0F, safe_div(chips.energy, pigment.a) - 0.5F * metal::length_squared(slope));
        const float roughness = phase_roughness(field.finish.roughness, record.chip_roughness, safe_div(chips.pigment.a, pigment.a), variance);
        return field.built(unpremultiply(pigment), chips.height, roughness, float4(coverage, coarse, coverage - coarse, 1.0F - coverage), float2(0.0F));
    }
};

#endif
