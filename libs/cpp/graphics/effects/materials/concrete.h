#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/profiles.h"

struct Concrete {
    shader_concrete record;

    struct Moments {
        float4 pigment;
        float3 surface;
        float2 slope;
        float energy;

        auto operator+(const Moments other) const -> Moments { return {pigment + other.pigment, surface + other.surface, slope + other.slope, energy + other.energy}; }

        auto operator*(const float share) const -> Moments { return {pigment * share, surface * share, slope * share, energy * share}; }
    };

    static auto chart(const Surface_location at, const metal::float2x2 frame, const float2 scale) -> Surface_location {
        return {float3((frame * at.point.xy) * scale, 0.0F), float3((frame * at.dx.xy) * scale, 0.0F), float3((frame * at.dy.xy) * scale, 0.0F)};
    }

    static auto section(const float2 position, const Surface_location at, const metal::float2x2 frame, const float2 radii, const float3 shape, const float depth) -> Moments {
        const float2 p = (frame * position) / radii;
        const float2 dx = (frame * at.dx.xy) / radii;
        const float2 dy = (frame * at.dy.xy) / radii;
        const float join = shape.z;
        const float2 lens = float2((metal::abs(p.x) - join) / (1.0F - join), p.y);
        const float2 normal = float2(lens.x * metal::sign(p.x) / (1.0F - join), p.y);
        const float2 diagonal(0.5F, 0.8660254F);
        const float2 across_diagonal = diagonal * float2(-1.0F, 1.0F);
        const float2 projections = float2(metal::dot(diagonal, p), metal::dot(across_diagonal, p));
        const float2 intercepts = shape.xy + 0.18F * float2(projections.x > 0.0F, projections.y < 0.0F);
        const float2 facets = projections / intercepts;
        const bool first = metal::abs(facets.x) >= metal::abs(facets.y);
        const float facet = metal::select(facets.y, facets.x, first);
        const float2 facet_normal = metal::select(across_diagonal / intercepts.y, diagonal / intercepts.x, first);
        const float oval = metal::length_squared(lens);
        const float q = metal::max(oval, facet * facet);
        const float2 dq = 2.0F * metal::select(normal, facet_normal * facet, facet * facet > oval);
        const float2 steps = metal::abs(float2(metal::dot(dq, dx), metal::dot(dq, dy)));
        const float hi = metal::max(steps.x, steps.y);
        const float lo = metal::min(steps.x, steps.y);
        const float edge = 1.0F - q;
        const float2 window = 0.5F * float2(hi + lo, hi - lo);
        const auto primitive = [](const float x) {
            const float t = metal::max(x, 0.0F);
            return t * float3(1.0F, 0.5F * t, t * t / 3.0F);
        };
        const auto second = [&](const float x) {
            const float t = metal::max(x, 0.0F);
            return t * primitive(t) * float3(0.5F, 1.0F / 3.0F, 0.25F);
        };
        const auto boundary = [&] {
            return lo <= hi * 0x1p-8F ? (primitive(edge + window.x) - primitive(edge - window.x)) / hi
                                      : ((second(edge + window.x) - second(edge + window.y)) - (second(edge - window.y) - second(edge - window.x))) / (hi * lo);
        };
        const float flattened = metal::max(0.0F, edge - (metal::length_squared(dx) + metal::length_squared(dy)) / 12.0F);
        const float3 point = edge >= window.x ? float3(1.0F, flattened, flattened * flattened + metal::length_squared(steps) / 12.0F) : edge <= -window.x ? float3(0.0F) : boundary();
        const float2 gradient = -2.0F * (dq / radii) * frame;
        const auto resolved = [&](const float3 m) -> Moments {
            return {float4(0.0F), float3(metal::saturate(m.x), depth * m.z, 0.0F), depth * m.y * gradient, depth * depth * m.z * metal::length_squared(gradient)};
        };
        const bool x_major = metal::length_squared(dx) >= metal::length_squared(dy);
        const float2 along = metal::select(dy, dx, x_major);
        const float2 across = metal::select(dx, dy, x_major);
        const float span = metal::length(along);
        const float resolved_share = detail_weight(span);
        const auto coarse = [&]() -> Moments {
            const float2 tangent = along / span;
            const float2 normal_to_line(-tangent.y, tangent.x);
            const float width = metal::abs(metal::dot(across, normal_to_line));
            const float a = metal::dot(p, tangent);
            const float b = metal::dot(p, normal_to_line);
            const auto line = [&] {
                const float r = metal::sqrt(metal::max(0.0F, 1.0F - b * b));
                const float2 ends = metal::clamp(a + 0.5F * span * float2(-1.0F, 1.0F), -r, r);
                return (ends.y - ends.x) / span;
            };
            const float coverage = width < 0.3F ? line() : disc_integral(p, 1.0F, metal::sqrt(span * width * M_1_PI_F)).x;
            const float coefficient = (1.0F - 0.35F * (1.0F - metal::saturate(0.5F * (shape.x + shape.y)))) * (1.0F - 0.25F * join);
            const float energy = (2.0F / 3.0F) * metal::length_squared(depth / radii);
            return Moments{float4(0.0F), float3(1.0F, depth / 3.0F, 0.0F), float2(0.0F), energy} * (coverage * coefficient);
        };
        return resolved_share < 1.0F ? resolved(point) * resolved_share + coarse() * (1.0F - resolved_share) : resolved(point);
    }

    auto aggregate(const Material_field field, const Surface_location at, const float3 cut, const float2 sizes, const float requested_pitch, const uint stream) const -> Moments {
        const float pitch = metal::max(requested_pitch, 2.0F * sizes.y);
        const float aperture = 0.5F * (metal::length(at.dx.xy) + metal::length(at.dy.xy)) / pitch;
        const auto rich = [&](const float3 site, const float span) {
            const float variation = filtered_gradient(site / (6.0F * pitch), span, branch(field.finish.seed, stream));
            return metal::saturate(record.aggregate_exposure + 2.5F * record.aggregate_exposure * (1.0F - record.aggregate_exposure) * variation);
        };
        const float2 normalization = sizes / pitch;
        const float cover = metal::max(0.0F, record.aggregate_cover);
        const float depth = cut.x - cover;
        const float relief = record.aggregate_relief;
        const float loss = 0.17F * cut.z;
        const float4 light = metal::mix(record.base, float4(record.aggregate_light.rgb, record.base.a), record.aggregate_light.a);
        const float4 dark = metal::mix(record.base, float4(record.aggregate_dark.rgb, record.base.a), record.aggregate_dark.a);
        const auto grain = [&](const float2 cell, const float2 local) -> Moments {
            const float offset = 0.38F * field.drawn(cell, stream).w;
            const float layer = metal::floor(depth / pitch - offset);
            const auto exposed = [&]() -> Moments {
                const uint key = branch(stream, as_type<uint>(layer));
                const float4 draw = field.drawn(cell, key);
                const float4 mark = field.drawn(cell, branch(key, 1U));
                const float radius = metal::mix(normalization.x, normalization.y, draw.z * draw.z);
                const float2 center = radius + (1.0F - 2.0F * radius) * draw.xy;
                const float2 position = local - center;
                const float reach = radius + aperture;
                const float half_height = radius * metal::mix(0.52F, 0.93F, mark.y);
                const float center_depth = layer + offset + half_height + (1.0F - 2.0F * half_height) * mark.z;
                const auto solid = [&]() -> Moments {
                    const float z = (depth / pitch - center_depth) / half_height;
                    const float radius_at_cut = radius * metal::sqrt(1.0F - z * z);
                    const float2 radii = pitch * radius_at_cut * float2(1.0F, metal::mix(0.49F, 0.91F, mark.x));
                    const auto frame = metal::transpose(rotation(2.0F * M_PI_F * mark.w));
                    const float proud = metal::min(cut.y, pitch * half_height * (1.0F + z));
                    const float differential = 0.12F * relief * (2.0F * mark.y - 1.0F);
                    const bool lost = mark.y < loss;
                    const float broken = cut.z * relief * (2.0F * mark.z - 1.0F);
                    const float displacement = metal::select(proud + differential + broken, -0.7F * pitch * half_height, lost);
                    const float3 shape(0.65F + 0.29F * mark.z, 0.68F + 0.3F * mark.x, 0.0F);
                    const Moments exposed_section = section(position * pitch, at, frame, radii, shape, displacement);
                    const float face = metal::mix(draw.z, mark.x, 0.68F);
                    const float4 pigment = metal::mix(dark, light, face);
                    const float area = exposed_section.surface.x;
                    return {pigment * area * float(!lost), float3(area * float(!lost), exposed_section.surface.y, area * float(lost)), exposed_section.slope, exposed_section.energy};
                };
                const float3 site((cell + center) * pitch, cover + center_depth * pitch);
                const bool contained = metal::abs(depth / pitch - center_depth) < half_height;
                return contained && metal::length_squared(position) <= reach * reach && draw.w < rich(site, 0.0F) ? solid() : Moments{};
            };
            return layer >= 0.0F ? exposed() : Moments{};
        };
        const float4 grading_moments(1.0F, 1.0F / 3.0F, 1.0F / 5.0F, 1.0F / 7.0F);
        const float2 band(normalization.x, normalization.y - normalization.x);
        const float radial_volume = metal::dot(grading_moments, float4(band.x * band.x * band.x, 3.0F * band.x * band.x * band.y, 3.0F * band.x * band.y * band.y, band.y * band.y * band.y));
        const float saturation = metal::saturate(depth / pitch);
        const float coverage = (4.0F / 3.0F) * M_PI_F * 0.66F * 0.70F * radial_volume * rich(float3(at.point.xy, cut.x), aperture / 6.0F) * saturation;
        const float mean_height = metal::mix(metal::min(cut.y, 0.35F * (sizes.x + sizes.y)), -0.32F * (sizes.x + sizes.y), loss);
        const float solid = coverage * (1.0F - loss);
        const float unresolved = safe_div(mean_height + relief * (0.12F + cut.z), sizes.y);
        const Moments mean{0.5F * (dark + light) * solid, float3(solid, coverage * mean_height / 3.0F, coverage * loss), float2(0.0F), coverage * unresolved * unresolved};
        return depth > 0.0F && sizes.y > 0.0F && record.aggregate_exposure > 0.0F ? disc_population(at.point.xy / pitch, aperture, mean, grain) : Moments{};
    }

    auto air(const Material_field field, const Surface_location at, const float depth, const metal::float2x2 board) const -> Moments {
        const float2 spec = metal::any(record.pore_sizes > 0.0F) ? record.pore_sizes : record.pore_pitch * float2(0.06F, 0.19F);
        const float2 sizes = metal::max(float2(0.0F), float2(metal::min(spec.x, spec.y), metal::max(spec.x, spec.y)));
        const float pitch = metal::max(record.pore_pitch, 2.0F * sizes.y);
        const float aperture = 0.5F * (metal::length(at.dx.xy) + metal::length(at.dy.xy)) / pitch;
        const float aspect = record.pore_aspect > 0.0F ? metal::min(record.pore_aspect, 1.0F) : 1.0F;
        const auto rate = [&](const float2 p, const float width, const bool formed) {
            const float density = record.pore_density * metal::select(0.48F, 1.0F, formed);
            const float2 domain = (board * p) / (pitch * float2(9.0F, 3.0F));
            const float clusters = record.pore_clustering > 0.0F ? filtered_gradient(domain, width / (3.0F * pitch), branch(field.finish.seed, 7U)) : 0.0F;
            return metal::saturate(density + 3.2F * record.pore_clustering * density * (1.0F - density) * clusters);
        };
        const auto population = [&](const bool formed) {
            const auto void_at = [&](const float2 cell, const float2 local) -> Moments {
                const float stagger = 0.36F * field.drawn(cell, 7U).w;
                const float layer = metal::floor(depth / pitch + stagger);
                const uint stream = formed ? 7U : branch(37U, as_type<uint>(layer));
                const float4 draw = field.drawn(cell, stream);
                const float size = metal::mix(sizes.x, sizes.y, draw.z * draw.z * metal::select(draw.z, 1.0F, formed));
                const float radius = size / pitch;
                const float2 center = radius + (1.0F - 2.0F * radius) * draw.xy;
                const float2 position = local - center;
                const float reach = radius + aperture;
                const auto shaped = [&]() -> Moments {
                    const float4 mark = field.drawn(cell, branch(stream, 1U));
                    const float cap = metal::min(record.pore_depth, size * metal::mix(0.33F, 1.12F, mark.z));
                    const float wall = 0.24F * cap * mark.y;
                    const float start = metal::max(0.0F, layer - stagger) * pitch;
                    const float span = (layer + 1.0F - stagger) * pitch - start;
                    const float z_radius = metal::select(metal::min(cap, 0.48F * span), cap + wall, formed);
                    const float center_z = metal::select(start + z_radius + (span - 2.0F * z_radius) * mark.y, -wall, formed);
                    const float dz = metal::abs(depth - center_z);
                    const auto open = [&]() -> Moments {
                        const float relative = dz / z_radius;
                        const float opening = size * metal::sqrt(1.0F - relative * relative);
                        const float2 radii = opening * float2(1.0F, metal::mix(aspect, 1.0F, mark.x * mark.x));
                        const auto frame = metal::transpose(rotation(2.0F * M_PI_F * mark.w));
                        const float lobe = 0.28F * float(mark.x < 0.20F) * mark.z * record.pore_clustering * float(formed);
                        return section(position * pitch, at, frame, radii, float3(1.1F, 1.1F, lobe), dz - z_radius);
                    };
                    const float chance = rate((cell + center) * pitch, 0.0F, formed);
                    return dz < z_radius && draw.w < chance ? open() : Moments{};
                };
                return size > 0.0F && metal::length_squared(position) <= reach * reach ? shaped() : Moments{};
            };
            const float spread = sizes.y - sizes.x;
            const float power = metal::select(3.0F, 2.0F, formed);
            const float mean_radius = sizes.x + spread / (power + 1.0F);
            const float mean_square = sizes.x * sizes.x + 2.0F * sizes.x * spread / (power + 1.0F) + spread * spread / (2.0F * power + 1.0F);
            const float mean_cap = metal::min(record.pore_depth, mean_radius * 0.725F);
            const float aspect_mean = (1.0F + 2.0F * aspect) / 3.0F;
            const float formed_share = metal::saturate(1.0F - safe_div(depth, mean_cap));
            const float bulk_share = (4.0F / 3.0F) * mean_cap / pitch * metal::saturate(safe_div(depth, mean_cap));
            const float area = M_PI_F * mean_square / (pitch * pitch) * aspect_mean;
            const float coverage = area * rate(at.point.xy, aperture * pitch, formed) * metal::select(bulk_share, formed_share, formed);
            const float slope = safe_div(mean_cap, mean_radius);
            const float energy = (2.0F / 3.0F) * slope * slope * (1.0F + 1.0F / (aspect_mean * aspect_mean));
            const Moments mean{float4(0.0F), coverage * float3(1.0F, -mean_cap / 3.0F, 0.0F), float2(0.0F), coverage * energy};
            return disc_population(at.point.xy / pitch, aperture, mean, void_at);
        };
        const bool aerated = record.pore_density > 0.0F && record.pore_depth > 0.0F && sizes.y > 0.0F;
        const Moments skin = aerated && depth < metal::min(record.pore_depth, 1.12F * sizes.y) ? population(true) : Moments{};
        const Moments bulk = aerated && depth > 0.0F ? population(false) : Moments{};
        return skin + bulk * (1.0F - skin.surface.x);
    }

    auto ties(const Surface_location at, const float radius) const -> float3 {
        const float2 pitch = record.panel / record.ties;
        const float2 half_pitch = 0.5F * pitch;
        const float2 ratio = metal::min(half_pitch / radius, 1.0F);
        const float2 root = metal::sqrt(1.0F - ratio * ratio);
        const float2 angles = metal::acos(ratio);
        const float2 caps = angles - ratio * root;
        const float2 radial_caps = 0.5F * angles - ratio * root * (1.0F + 2.0F * ratio * ratio) / 6.0F;
        const float scale = (radius / pitch.x) * (radius / pitch.y);
        const float area = (M_PI_F - 2.0F * (caps.x + caps.y)) * scale;
        const float radial = (0.5F * M_PI_F - 2.0F * (radial_caps.x + radial_caps.y)) * scale;
        const float box = metal::length_squared(half_pitch / radius) / 3.0F;
        const float3 mean = radius < metal::length(half_pitch) ? float3(area, area - radial, 2.0F * radial) : float3(1.0F, 1.0F - box, 2.0F * box);
        const float2 site = at.point.xy / pitch;
        const float aperture = metal::sqrt(M_1_PI_F * metal::abs(at.dx.x * at.dy.y - at.dx.y * at.dy.x));
        const auto hole = [&](const float2, const float2 local) { return disc_bowl((local - 0.5F) * pitch, radius, aperture); };
        const float scaled = 0.5F * (metal::length(at.dx.xy) + metal::length(at.dy.xy)) / metal::min(pitch.x, pitch.y);
        return radius <= metal::min(half_pitch.x, half_pitch.y) ? disc_population(site, scaled, mean, hole) : metal::mix(mean, hole(float2(0.0F), metal::fract(site)), detail_weight(scaled));
    }

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 point = at.point.xy;
        const float2 panel = point / record.panel;
        const float grain_pitch = record.aggregate_pitch > 0.0F ? record.aggregate_pitch : 0.45F * record.pore_pitch;
        const float2 nominal = metal::any(record.aggregate_sizes > 0.0F) ? record.aggregate_sizes : grain_pitch * float2(0.19F, 0.43F);
        const float2 sizes = metal::max(float2(0.0F), float2(metal::min(nominal.x, nominal.y), metal::max(nominal.x, nominal.y)));
        const float2 fiber = bearing(record.board_angle);
        const auto board = metal::transpose(rotation(fiber));
        const auto planks = chart(at, board, float2(1.0F / record.board_width));
        const float relief = metal::abs(record.board_relief);
        const float mortar_texture = record.paste_relief;
        const float wash = metal::saturate(record.wash);
        const float fracture = metal::saturate(record.fracture);
        const float removal = metal::max(0.0F, record.removal_depth);
        const float form_depth = metal::max(relief, 0.08F * record.pore_pitch);
        const float form = metal::exp2(-removal / form_depth) * (1.0F - fracture);
        const auto relief_field = [&](const Surface_location site, const uint stream, const metal_octaves_parameters frequency) {
            return filtered_fbm(site, frequency, branch(field.finish.seed, stream));
        };
        const auto paste_site = chart(at, metal::float2x2(1.0F), float2(4.0F / grain_pitch));
        const float3 paste_grain = relief_field(paste_site, 17U, {2.0F, 0.57F, 2.1F});
        const auto break_site = chart(at, metal::float2x2(1.0F), float2(0.6F / grain_pitch));
        const float broken = fracture > 0.0F ? relief_field(break_site, 19U, {3.0F, 0.56F, 2.23F}).x : 0.0F;
        const float broken_depth = fracture * metal::max(sizes.y, metal::abs(record.aggregate_relief)) * (1.0F + 1.7F * broken);

        const float tie_depth = metal::max(0.0F, record.tie_depth);
        const float tie_remaining = metal::max(0.0F, tie_depth - removal);
        const float tie_section = metal::sqrt(safe_div(tie_remaining, tie_depth, float(removal == 0.0F)));
        const float opening = record.tie_radius * tie_section;
        const float sleeve = metal::max(0.0F, record.tie_radius - tie_depth) * tie_section;
        const bool has_ties = opening > 0.0F && metal::all(record.ties > 0.0F);
        const float3 tie = has_ties ? ties(at, opening) : float3(0.0F);
        const float3 plug = has_ties && sleeve > 0.0F ? ties(at, sleeve) : float3(0.0F);
        const float groove = metal::max(0.0F, record.joint_depth);
        const float joint_depth = metal::max(0.0F, groove - removal) + float(removal == 0.0F) * metal::min(0.0F, record.joint_depth);
        const float trimmed = metal::saturate(safe_div(removal, groove, float(removal > 0.0F)));
        const float joint_section = metal::sqrt(1.0F - metal::sqrt(trimmed));
        const float joint_width = record.joint_width * joint_section;
        const auto joint_at = [&](const uint axis) {
            const float pitch = record.panel[axis];
            const float r = metal::clamp(joint_width / pitch, 0.0F, 0.5F);
            const float2 steps = float2(at.dx[axis], at.dy[axis]) / pitch;
            const float distance = metal::abs(metal::fract(panel[axis] + 0.5F) - 0.5F);
            const auto seam = [&] {
                const float2 stretch = metal::select(float2(18.0F, 4.0F), float2(4.0F, 18.0F), axis != 0U);
                const auto site = chart(at, metal::float2x2(1.0F), stretch / record.panel);
                const float3 phase = float3(panel[axis], steps) + r * relief_field(site, 13U + axis, {2.0F, 0.5F, 2.0F});
                return Band_profile{r}(phase.x, phase.yz);
            };
            const float2 extent = metal::abs(steps);
            return r > 0.0F && distance < 2.0F * r + 0.5F * (extent.x + extent.y) ? seam() : float4(0.0F);
        };
        const float4 joint_x = joint_at(0U);
        const float4 joint_y = joint_at(1U);
        const float joint = 1.0F - (1.0F - joint_x.x) * (1.0F - joint_y.x);
        const float joint_height = 1.0F - (1.0F - joint_x.y) * (1.0F - joint_y.y);
        const float edge_share = (1.0F - tie.x) * (1.0F - joint);

        const auto plank = [&] {
            const float row = metal::floor(planks.point.y);
            const float4 stock = field.drawn(float2(metal::floor(panel.x), row), 10U);
            const float2 plank_point(planks.point.x + 13.0F * stock.x, metal::fract(planks.point.y));
            const float2 knot_delta = float2(metal::fract(plank_point.x * 0.32F) - stock.z, plank_point.y - stock.y);
            const float twist = metal::exp2(-metal::length_squared(knot_delta * float2(9.0F, 4.5F)));
            const float2 grain_scale(1.0F, 29.0F);
            const Surface_location transfers{
                float3(grain_scale * (plank_point + float2(0.0F, twist * knot_delta.y)), 0.0F), planks.dx * float3(grain_scale, 1.0F), planks.dy * float3(grain_scale, 1.0F)
            };
            const float3 fibers = relief_field(transfers, 10U, {2.0F, 0.47F, 2.0F});
            const float3 wave = float3(30.0F, 2.1F + stock.w, 0.0F);
            const float saw = harmonic(planks, metal::dot(float3(plank_point, 0.0F), wave), wave).x;
            return float2(fibers.x + 0.2F * saw + 0.13F * (stock.y - 0.5F), twist);
        };
        const float2 wood = relief > 0.0F && edge_share > 0.0F ? plank() : float2(0.0F);
        const float bevel = metal::min(0.025F, relief / record.board_width);
        const float4 boardline = Band_profile{bevel}(planks.point.y, float2(planks.dx.y, planks.dy.y));
        const float transferred = record.board_relief * (wood.x - boardline.y);
        const float local_depth = metal::max(0.0F, removal + broken_depth + (1.0F - form) * transferred);
        const float3 cut(local_depth, wash * removal, fracture);
        const bool open_stock = local_depth > metal::max(0.0F, record.aggregate_cover) && record.aggregate_exposure > 0.0F;
        const Moments gravel = open_stock ? aggregate(field, at, cut, sizes, grain_pitch, 9U) : Moments{};
        const Moments sand = open_stock ? aggregate(field, at, cut, 0.22F * sizes, 0.27F * grain_pitch, 21U) : Moments{};
        const Moments stock = gravel + sand * (1.0F - metal::saturate(gravel.surface.x + gravel.surface.z));
        const float mineral = metal::saturate(stock.surface.x);
        const float dislodged = metal::saturate(stock.surface.z);
        const Moments pores = air(field, at, local_depth, board) * metal::saturate(1.0F - mineral - dislodged);
        const float porosity = pores.surface.x + dislodged;
        const auto runoff = metal::transpose(rotation(bearing(record.stain_angle)));
        const float stain_scale = record.stain_scale > 0.0F ? record.stain_scale : metal::sqrt(record.panel.x * record.panel.y);
        const float stain = metal::saturate(0.5F + 1.25F * relief_field(chart(at, runoff, float2(0.12F, 2.2F) / stain_scale), 8U, {2.0F, 0.57F, 2.11F}).x);
        const float stain_amount = stain * record.stain_strength;
        const float4 matrix = metal::mix(record.base, record.stain, stain_amount);
        const float4 paste = matrix * float4(float3(1.0F + 0.11F * paste_grain.x + 0.045F * form * wood.x), 1.0F);
        const float4 chips = metal::mix(stock.pigment, stock.surface.x * record.stain, 0.22F * stain_amount);
        const float4 face = (1.0F - mineral) * paste + chips;
        const float4 joint_color = metal::mix(face, record.recess, 0.45F * joint);
        const float4 color = metal::mix(joint_color, matrix, tie.x) + 0.65F * plug.x * (record.recess - matrix);

        const float texture_depth = metal::mix(1.0F, 0.32F, metal::saturate(removal / grain_pitch) * (1.0F - wash) * (1.0F - fracture)) * mortar_texture;
        const float cavity = tie_remaining * (0.74F * tie.y + 0.26F * plug.y);
        const float solid_paste = metal::saturate(1.0F - mineral - porosity);
        const float interior = solid_paste * (texture_depth * paste_grain.x + form * record.board_relief * wood.x) - (1.0F - mineral) * form * record.board_relief * boardline.y;
        const float height = -removal + edge_share * (interior + stock.surface.y + pores.surface.y - broken_depth) - (1.0F - tie.x) * joint_depth * joint_height - cavity;
        const auto unresolved = [](const float4 profile, const float slope) { return slope * slope * metal::max(0.0F, profile.w - profile.z * profile.z); };
        const float band_slope = safe_div(joint_depth, joint_width);
        const float tie_slope = safe_div(tie_remaining, opening);
        const float wood_slope = form * safe_div(relief, bevel * record.board_width);
        const float grain_slope = texture_depth * 4.0F / grain_pitch;
        const float retained = detail_weight(paste_site.footprint());
        const float micro = grain_slope * grain_slope * (1.0F - retained * retained) * solid_paste;
        const float energy = stock.energy + pores.energy - metal::length_squared(stock.slope + pores.slope);
        const float variance =
            edge_share * (metal::max(0.0F, energy) + micro + unresolved(boardline, wood_slope)) + unresolved(joint_x, band_slope) + unresolved(joint_y, band_slope) + tie_slope * tie_slope * tie.z;
        const float binder = metal::saturate(field.finish.roughness + 0.12F * porosity + 0.11F * fracture + 0.06F * paste_grain.x);
        const float stone = metal::saturate(record.aggregate_roughness + 0.13F * fracture);
        const float roughness = phase_roughness(binder, stone, mineral * edge_share, variance);
        const float imprint = safe_div(relief, form_depth) * form * edge_share * (1.0F - mineral) * (1.0F - 0.46F * wood.y);
        return field.built(color, height, roughness, float4(stain, porosity * edge_share, tie.x, joint * (1.0F - tie.x)), axial_moment(fiber), imprint);
    }
};

#endif
