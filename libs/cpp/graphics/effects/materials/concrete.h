#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/formwork.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

struct Concrete {
    shader_concrete record;

    static auto size_range(const float2 range, const float2 fallback) -> float2 {
        const float2 nominal = metal::any(range > 0.0F) ? range : fallback;
        return metal::max(float2(metal::min(nominal.x, nominal.y), metal::max(nominal.x, nominal.y)), 0.0F);
    }

    auto air(const Material_field field, const Surface_location at, const metal::float2x2 board) const -> Surface_moments {
        const auto evaluated = [&]() -> Surface_moments {
            const float2 sizes = size_range(record.pore_sizes, record.pore_pitch * float2(0.06F, 0.19F));
            const float pitch = metal::max(record.pore_pitch, 2.0F * sizes.y);
            const auto footprint = chart_footprint(at);
            const float reach = footprint.reach();
            const auto cells = footprint / float2(pitch);
            const float aspect = record.pore_aspect > 0.0F ? metal::min(record.pore_aspect, 1.0F) : 1.0F;
            const float clustering = metal::saturate(record.pore_clustering);
            const float depth = at.point.z;
            const auto intensity = [&](const float2 point, const float width) {
                const float2 place = (board * point) / (pitch * float2(8.4F, 4.7F));
                const float variation = clustering > 0.0F ? filtered_gradient(place, width / (4.7F * pitch), branch(field.finish.seed, 7U)) : 0.0F;
                return metal::saturate(record.pore_density) * metal::max(0.12F, 1.0F + 3.2F * clustering * variation);
            };
            const auto floor_color = [&](const float tone) { return Formwork::recessed(record, 0.14F + 0.38F * tone); };
            const auto cap_at = [&](const float radius, const float mark) { return metal::min(record.pore_depth, radius * metal::mix(0.42F, 1.12F, mark)); };
            const float cap_limit = cap_at(sizes.y, 1.0F);
            constexpr float skin_depth = 0.28F;
            const auto population = [&](const bool formed) {
                const float power = metal::select(3.0F, 2.35F, formed);
                const float rate = metal::select(0.24F, 0.5F, formed);
                const float extent = metal::select(1.0F, 1.16F, formed);
                const auto radius_at = [&](const float mark) { return metal::mix(sizes.x, sizes.y, metal::powr(mark, power)); };
                const auto body = [&](const float2 point, const float radius, const float cap, const float thin, const float angle, const float center_z, const float4 pigment) -> Surface_moments {
                    const float relative = (depth - center_z) / cap;
                    const float opening = 1.0F - metal::abs(relative);
                    const auto open = [&]() -> Surface_moments {
                        const auto orient = metal::transpose(rotation(angle));
                        const float2 stretch(1.0F, 1.0F / thin);
                        const float2 p = (orient * point) * stretch;
                        const float2 x = (orient * at.dx.xy) * stretch;
                        const float2 y = (orient * at.dy.xy) * stretch;
                        const float r = radius * metal::sqrt(opening);
                        const float2 dz(at.dx.z, at.dy.z);
                        const float2 shift = (0.5F * metal::sign(relative) / metal::max(cap * opening, metal::length(dz))) * dz;
                        return Surface_moments::depression(disc_moments(p, x + shift.x * p, y + shift.y * p, r), r, cap / (radius * radius), pigment, stretch, orient);
                    };
                    return opening > 0.0F && metal::length_squared(point) < (radius + reach) * (radius + reach) ? open() : Surface_moments{};
                };
                const auto candidate = [&](const float2 cell, const float2 local, const float layer, const uint stream) -> Surface_moments {
                    const uint key = branch(stream, as_type<uint>(layer));
                    const float4 draw = field.drawn(cell, key);
                    const float2 point = (local - draw.xy) * pitch;
                    const float radius = radius_at(draw.z);
                    const float bound = extent * radius + reach;
                    const auto accepted = [&]() -> Surface_moments {
                        const float4 shape = field.drawn(cell, branch(key, 1U));
                        const float cap = cap_at(radius, shape.z);
                        const float thin = metal::mix(aspect, 1.0F, shape.x * shape.x);
                        const float angle = math_tau * shape.w;
                        const float z = metal::select((layer + shape.y) * pitch, -skin_depth * cap * shape.y, formed);
                        const float4 pigment = floor_color(field.drawn(cell, branch(key, 2U)).x);
                        const Surface_moments main = formed || z >= cap ? body(point, radius, cap, thin, angle, z, pigment) : Surface_moments{};
                        const float2 offset = 0.61F * radius * bearing(angle + M_PI_2_F * shape.x);
                        const bool paired = formed && draw.z > 0.6F && shape.y < 0.35F * clustering;
                        const Surface_moments lobe = paired ? body(point - offset, 0.55F * radius, 0.68F * cap, thin, angle + 0.6F, z, pigment) : Surface_moments{};
                        return main.cavity(lobe);
                    };
                    return radius > 0.0F && metal::length_squared(point) < bound * bound && draw.w < rate * intensity(at.point.xy - point, 0.0F) ? accepted() : Surface_moments{};
                };
                const auto resolved = [&] {
                    const float z = depth / pitch;
                    const float first = metal::max(0.0F, metal::floor(z - cap_limit / pitch));
                    const uint count = uint(metal::clamp(metal::floor(z + cap_limit / pitch) - first + 1.0F, 1.0F, 4.0F));
                    return cells.cells(float2(extent * sizes.y / pitch), Surface_moments{}, [&](const float2 cell, const float2 local, const Surface_moments held) {
                        const auto bulk = [&] {
                            return fold(0U, count, 1U, held, [&](const uint layer, const Surface_moments sum) { return sum.cavity(candidate(cell, local, first + float(layer), 37U)); });
                        };
                        return formed ? held.cavity(candidate(cell, local, 0.0F, 7U)).cavity(candidate(cell, local, 0.0F, branch(7U, 9U))) : bulk();
                    });
                };
                const auto unresolved = [&] {
                    const float thin = metal::mix(aspect, 1.0F, 1.0F / 3.0F);
                    const float inverse = aspect < 1.0F ? metal::atan(metal::sqrt((1.0F - aspect) / aspect)) * metal::rsqrt(aspect * (1.0F - aspect)) : 1.0F;
                    const float fraction = M_PI_F * metal::saturate(rate * intensity(at.point.xy, reach)) / (pitch * pitch);
                    const auto averaged = [&](const float radius, const float cap) -> Surface_moments {
                        const float depth_ratio = safe_div(depth, cap);
                        const float skin = metal::saturate(1.0F - depth_ratio);
                        const float2 exposed(metal::fdim(skin, skin_depth), skin);
                        const float enter = metal::saturate(depth_ratio);
                        const float leave = metal::saturate(2.0F - depth_ratio);
                        const float2 bulk =
                            (cap / pitch)
                            * metal::select(float2(enter * enter / 2.0F, enter * enter * enter / 3.0F), (2.0F - leave * leave * float2(1.0F, leave)) / float2(2.0F, 3.0F), depth_ratio > 1.0F);
                        const float2 opening = metal::select(bulk, metal::saturate(skin / skin_depth) * float2(0.5F * (exposed.x + exposed.y), uniform_mean_square(exposed)), formed);
                        const float2 area = thin * radius * radius * opening;
                        return {floor_color(0.5F) * area.x, float3(area.x, float2(0.0F)), float2(0.0F), -0.5F * cap * area.y, opening.y * cap * cap * (thin + inverse)};
                    };
                    const auto integrate = [&](const uint i, const Surface_moments held) {
                        const float radius = radius_at(0.5F + (float(i) - 1.0F) * metal::sqrt(0.15F));
                        const float node = 0.5F * metal::rsqrt(3.0F);
                        const auto profile = [&](const float mark) { return averaged(radius, cap_at(radius, mark)); };
                        return held + (profile(0.5F - node) + profile(0.5F + node)) * (i == 1U ? 8.0F : 5.0F);
                    };
                    const auto mean = fold(0U, 3U, 1U, Surface_moments{}, integrate) * (fraction / 36.0F);
                    return formed ? mean.cavity(mean) : mean;
                };
                return crossfade(detail_weight(reach / (pitch - extent * sizes.y)), resolved, unresolved);
            };
            const Surface_moments skin = depth < cap_limit ? population(true) : Surface_moments{};
            const Surface_moments bulk = depth > 0.0F ? population(false) : Surface_moments{};
            return skin.cavity(bulk);
        };
        return record.pore_density > 0.0F && record.pore_depth > 0.0F && record.pore_pitch > 0.0F ? evaluated() : Surface_moments{};
    }

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float grain_pitch = record.aggregate_pitch > 0.0F ? record.aggregate_pitch : 0.0042F;
        const float2 sizes = size_range(record.aggregate_sizes, grain_pitch * float2(0.19F, 0.43F));
        const float paste_scale = record.paste_scale > 0.0F ? record.paste_scale : 0.0012F;
        const float matrix_scale = record.matrix_scale > 0.0F ? record.matrix_scale : 0.052F;
        const float contrast = metal::max(0.0F, record.paste_contrast);
        const float2 fiber = bearing(record.board_angle);
        const auto board = metal::transpose(rotation(fiber));
        const Formwork form{record};
        const float4 lining = form.facing(field, at, board);
        const float wash = metal::saturate(record.wash);
        const float fracture = metal::saturate(record.fracture);
        const float removal = metal::max(0.0F, record.removal_depth);
        const float wash_clearance = 0.71F * wash * sizes.y;
        const float fracture_scale = metal::max(3.1F * sizes.y, grain_pitch);
        const auto fracture_at = [&] {
            const float3 chips = filtered_fbm(at * float3(float2(1.0F / fracture_scale), 0.0F), {3.0F, 0.57F, 2.22F}, branch(field.finish.seed, 19U));
            const float height = 0.31F + metal::abs(0.24F + chips.x);
            const float2 steps = metal::sign(0.24F + chips.x) * chips.yz;
            return fracture * metal::max(sizes.y, metal::abs(record.aggregate_relief)) * float3(height, steps);
        };
        const float3 split = fracture > 0.0F ? fracture_at() : float3(0.0F);
        const float removal_depth = removal + wash_clearance + split.x;
        const float inward = at.point.z + removal_depth;
        const float depth = metal::max(0.0F, inward);
        const float active = float(inward >= 0.0F);
        const Surface_location stock_at{float3(at.point.xy, depth), float3(at.dx.xy, active * (at.dx.z + split.y)), float3(at.dy.xy, active * (at.dy.z + split.z))};
        const bool cut_face = inward > 0.0F;
        const float lining_cut = inward + lining.x;
        const float paste_depth = metal::select(0.0F, metal::max(0.0F, lining_cut), cut_face);
        const Surface_location paste_at{float3(at.point.xy, paste_depth), stock_at.dx, stock_at.dy};
        const float lapped = (1.0F - wash) * (1.0F - fracture) * metal::smoothstep(0.0F, paste_scale, removal);
        const float loading = 0.76F * metal::saturate(record.aggregate_exposure);
        const float cover = metal::max(0.0F, record.aggregate_cover);
        constexpr float finer = 0.22F;
        const float2 widths = 2.0F * float2(sizes.y, metal::max(sizes.x, finer * sizes.y));
        const material_packing stock{
            .grading = {.openings = float4(widths, finer * widths), .passing = float4(1.0F, 0.31F, 0.31F, 0.0F), .finest = 0.5F * finer * widths.y},
            .shape = angular_shape(0.55F),
            .volume = loading,
            .patch = 6.0F * grain_pitch,
            .segregation = 0.6F,
            .seed = branch(field.finish.seed, 9U)
        };
        const float4 light = metal::mix(record.base, float4(record.aggregate_light.rgb, record.base.a), record.aggregate_light.a);
        const float4 dark = metal::mix(record.base, float4(record.aggregate_dark.rgb, record.base.a), record.aggregate_dark.a);
        const auto aggregate_tone = [&](const uint grade, const float mark) { return premultiply(metal::mix(metal::mix(dark, light, mark), record.base, 0.48F * float(grade >= 2U))); };
        const auto aggregate_color = [&](const uint grade, const float4 mark, const float3 point, const float width) {
            const float mineral = filtered_gradient(point * 5.0F + 11.0F * mark.xyz, 5.0F * width, branch(stock.seed, 13U + grade));
            return aggregate_tone(grade, mark.x) * float4(float3(1.0F + 0.23F * mineral), 1.0F);
        };
        const float struck = depth - wash_clearance;
        const Surface_location face{float3(at.point.xy, -struck), float3(at.dx.xy, 0.0F), float3(at.dy.xy, 0.0F)};
        const material_exposure exposure{.cut = metal::max(struck - cover, 0.0F), .recess = wash_clearance, .hold = float2(0.35F, 0.25F) * fracture};
        const auto cut = stone_moments(stock, face, exposure, record.aggregate_relief * (0.22F - 0.16F * lapped), aggregate_color);
        const Surface_moments stone{cut.pigment, cut.coverage, cut.slope, cut.height + wash_clearance, cut.energy};
        const float mineral = metal::saturate(stone.coverage.x + stone.coverage.y);
        const float pullout = metal::saturate(stone.coverage.z);
        const Surface_moments pores = air(field, paste_at, board) * metal::saturate(1.0F - mineral - pullout);
        const float porosity = metal::saturate(pores.coverage.x + pullout);
        const float binder = metal::saturate(1.0F - mineral - porosity);
        const Surface_moments tie = form.ties(field, at, depth);
        const float untied = 1.0F - tie.coverage.x;
        const auto joint = form.joints(field, at, depth);
        const auto seam = joint * untied;
        const float joint_area = seam.coverage.x;
        const float solid_share = untied - joint_area;
        const float transfer = metal::max3(metal::abs(record.board_relief), metal::abs(record.board_lift), metal::abs(record.saw_depth));
        const float transfer_depth = record.board_transfer_depth > 0.0F ? record.board_transfer_depth : transfer;
        const float retains = (transfer_depth > 0.0F ? metal::exp2(-paste_depth / transfer_depth) : float(paste_depth == 0.0F)) * (1.0F - fracture);
        const float form_height = metal::select(lining.x, metal::min(0.0F, lining_cut), cut_face);
        const auto texture = [&](const float scale, const uint stream, const metal_octaves_parameters octaves) {
            return filtered_fbm(stock_at * float3(1.0F / scale), octaves, branch(field.finish.seed, stream));
        };
        const float3 matrix = texture(matrix_scale, 15U, {2.0F, 0.52F, 2.29F});
        const float3 paste = texture(paste_scale, 17U, {2.0F, 0.49F, 2.47F});
        const float contact_tone = retains * lining.y;
        const auto deposition = [&] {
            const float2 fall = bearing(record.stain_angle);
            const auto runoff = metal::transpose(rotation(fall));
            const float scale = record.stain_scale > 0.0F ? record.stain_scale : 0.35F * metal::sqrt(record.panel.x * record.panel.y);
            const float2 panel = metal::floor(at.point.xy / record.panel);
            const float2 crossfall = metal::abs(at.differential(float3(-fall.y, fall.x, 0.0F)));
            const float blur = (crossfall.x + crossfall.y) / scale;
            const auto leak = [&](const float2 id) {
                const float4 mark = field.drawn(id, 8U);
                const float2 source = (id + float2(mark.x, mark.y > 0.82F ? 0.5F : 0.0F)) * record.panel;
                const float2 path = (runoff * (at.point.xy - source)) / scale;
                const float spread = 0.04F + 0.11F * metal::max(0.0F, path.x);
                const float drift = 0.16F * matrix.x * metal::saturate(path.x);
                const float downstream = metal::smoothstep(-0.06F, 0.08F, path.x) * metal::exp2(-2.4F * metal::max(0.0F, path.x));
                const float width = spread + blur;
                return mark.z * downstream * (spread / width) * metal::exp2(-metal::powr(metal::abs((path.y + drift) / width), 1.3F));
            };
            const float2 upstream = metal::sign(fall);
            const float2 weight = metal::abs(fall) / metal::max(metal::abs(fall.x), metal::abs(fall.y));
            const auto reach = [&](const float2 offset, const float share) { return share > 0.0F ? share * leak(panel - offset) : 0.0F; };
            const float source =
                metal::max(metal::max(leak(panel), reach(float2(upstream.x, 0.0F), weight.x)), metal::max(reach(float2(0.0F, upstream.y), weight.y), reach(upstream, metal::min(weight.x, weight.y))));
            return metal::saturate(source + 0.22F * tie.coverage.x + 0.27F * joint.coverage.x) * retains;
        };
        const float stain = record.stain_strength > 0.0F ? deposition() : 0.0F;
        const float pigment_share = metal::saturate(stain * record.stain_strength);
        const float3 density = 1.0F + float3(1.07F, 1.0F, 0.92F) * contrast * (0.83F * matrix.x + 0.38F * paste.x) + contact_tone;
        const float4 paste_color = metal::mix(premultiply(record.base) * float4(metal::max(float3(0.0F), density), 1.0F), premultiply(record.stain), pigment_share);
        const float4 stone_color = metal::mix(stone.pigment, premultiply(record.stain, mineral), 0.23F * pigment_share);
        const float4 pore_color = pores.pigment + pullout * Formwork::recessed(record, 0.41F);
        const float4 face = binder * paste_color + stone_color + pore_color;
        const float seam_mix = 0.34F * metal::clamp(safe_div(metal::abs(seam.height), metal::abs(record.joint_depth)), 0.0F, untied);
        const float4 color = solid_share * face + joint_area * paste_color + seam_mix * (premultiply(record.recess) - paste_color) + tie.pigment;
        const float paste_relief = record.paste_relief * (1.0F - 0.78F * lapped + 0.34F * wash + 0.62F * fracture);
        const float paste_height = binder * (form_height + paste_relief * (paste.x + 0.23F * matrix.x));
        const float height = -removal_depth + solid_share * (paste_height + stone.height + pores.height) + seam.height + tie.height;
        const float retained = detail_weight(stock_at.footprint() / paste_scale);
        const float micro_slope = paste_relief / paste_scale;
        const float micro = micro_slope * micro_slope * (1.0F - retained * retained) * binder;
        const float2 pore_slope = (metal::transpose(surface_chart(stock_at)) * float3(pores.slope, 0.0F)).xy;
        const float variance = metal::fdim(stone.energy + pores.energy, metal::length_squared(stone.slope + pore_slope));
        const float edge_variance = (tie + seam).variance();
        const float unresolved = solid_share * (variance + micro + retains * retains * lining.w) + edge_variance;
        const float paste_response = 0.26F * matrix.x + 0.17F * paste.x - 0.12F * contact_tone + 0.08F * pigment_share;
        const float paste_roughness = metal::saturate(field.finish.surface.roughness * (1.0F - 0.30F * lapped) + 0.13F * fracture + 0.08F * wash + paste_response);
        const float mineral_roughness = metal::saturate(record.aggregate_roughness + 0.14F * fracture + 0.075F * wash);
        const float cavity_roughness = metal::min(1.0F, 0.73F + 0.19F * fracture);
        const float tie_roughness = metal::mix(0.78F, 0.61F, metal::saturate(record.tie_fill));
        const float4 phases = roughness_variance(float4(paste_roughness, mineral_roughness, cavity_roughness, tie_roughness));
        const float4 shares(solid_share * binder + joint_area, solid_share * stone.coverage.x, solid_share * porosity, tie.coverage.x);
        const float grit = metal::saturate(metal::mix(paste_roughness, mineral_roughness, 0.4F) + 0.08F * wash);
        const float roughness = variance_roughness(metal::dot(phases, shares) + solid_share * stone.coverage.y * roughness_variance(grit) + unresolved);
        const float facing_slope = safe_div(53.0F * metal::abs(record.board_relief), record.board_width) + safe_div(metal::abs(record.saw_depth), record.saw_spacing);
        const float imprint = (1.0F - lapped) * retains * solid_share * binder * lining.z * (1.0F - metal::exp2(-8.0F * metal::max(0.0F, facing_slope)));
        return field.built(unpremultiply(color), height, roughness).marked(float4(stain, shares.zw, joint_area)).oriented(axial_moment(fiber), imprint);
    }
};

#endif
