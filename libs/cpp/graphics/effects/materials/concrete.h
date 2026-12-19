#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/aggregate.h"

struct Concrete {
    shader_concrete record;

    auto recessed(const float tint) const -> float4 { return metal::mix(premultiply(record.base), premultiply(record.recess), tint); }

    static auto size_range(const float2 range, const float2 fallback) -> float2 {
        const float2 nominal = metal::any(range > 0.0F) ? range : fallback;
        return metal::max(float2(metal::min(nominal.x, nominal.y), metal::max(nominal.x, nominal.y)), 0.0F);
    }

    static auto depression(
        const Disc_moments disk, const float radius, const float lift, const float4 pigment, const float2 stretch = float2(1.0F), const metal::float2x2 frame = metal::float2x2(1.0F))
        -> Surface_moments {
        const float height = -lift * metal::max(0.0F, metal::fma(radius * radius, disk.area, -disk.radial_second()));
        const float2 scale = 2.0F * lift * stretch;
        return {pigment * disk.area, float3(disk.area, float2(0.0F)), (disk.first * scale) * frame, height, metal::dot(disk.squares, scale * scale)};
    }

    auto air(const Material_field field, const Surface_location at, const metal::float2x2 board) const -> Surface_moments {
        const auto evaluated = [&]() -> Surface_moments {
            const float2 sizes = size_range(record.pore_sizes, record.pore_pitch * float2(0.06F, 0.19F));
            const float pitch = metal::max(record.pore_pitch, 2.0F * sizes.y);
            const float reach = planar_reach(at);
            const float aspect = record.pore_aspect > 0.0F ? metal::min(record.pore_aspect, 1.0F) : 1.0F;
            const float clustering = metal::saturate(record.pore_clustering);
            const float depth = at.point.z;
            const auto intensity = [&](const float2 point, const float width) {
                const float2 place = (board * point) / (pitch * float2(8.4F, 4.7F));
                const float variation = clustering > 0.0F ? filtered_gradient(place, width / (4.7F * pitch), branch(field.finish.seed, 7U)) : 0.0F;
                return metal::saturate(record.pore_density) * metal::max(0.12F, 1.0F + 3.2F * clustering * variation);
            };
            const auto floor_color = [&](const float tone) { return recessed(0.14F + 0.38F * tone); };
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
                        return depression(disc_moments(p, x + shift.x * p, y + shift.y * p, r), r, cap / (radius * radius), pigment, stretch, orient);
                    };
                    return opening > 0.0F && metal::length_squared(point) < (radius + reach) * (radius + reach) ? open() : Surface_moments{};
                };
                const auto candidate = [&](const float2 cell, const float layer, const uint stream) -> Surface_moments {
                    const uint key = branch(stream, as_type<uint>(layer));
                    const float4 draw = field.drawn(cell, key);
                    const float2 center = (cell + draw.xy) * pitch;
                    const float2 point = at.point.xy - center;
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
                    return radius > 0.0F && metal::length_squared(point) < bound * bound && draw.w < rate * intensity(center, 0.0F) ? accepted() : Surface_moments{};
                };
                const auto resolved = [&] {
                    const float3 grid = at.point / pitch;
                    const float3 cell = metal::floor(grid);
                    const float3 local = grid - cell;
                    const float bound = (extent * sizes.y + reach) / pitch;
                    const float side = metal::select(-1.0F, 1.0F, local.z >= 0.5F);
                    const auto sample = [&](const uint index, const Surface_moments held) {
                        const float2 offset = float2(index % 3U, index / 3U) - 1.0F;
                        const float2 place = cell.xy + offset;
                        const float2 outside = metal::max(metal::abs(local.xy - offset - 0.5F) - 0.5F, 0.0F);
                        const auto nearby = [&] {
                            const auto layer = [&](const float delta) {
                                return metal::abs(local.z - delta - 0.5F) < 0.5F + cap_limit / pitch && cell.z + delta >= 0.0F ? candidate(place, cell.z + delta, 37U) : Surface_moments{};
                            };
                            return formed ? candidate(place, 0.0F, 7U).cavity(candidate(place, 0.0F, branch(7U, 9U))) : candidate(place, cell.z, 37U).cavity(layer(side)).cavity(layer(-side));
                        };
                        return metal::length_squared(outside) <= bound * bound ? held.cavity(nearby()) : held;
                    };
                    return fold(0U, 9U, 1U, Surface_moments{}, sample);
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

    auto ties(const Material_field field, const Surface_location at, const float depth) const -> Surface_moments {
        const auto evaluated = [&] {
            const float2 pitch = record.panel / record.ties;
            const float reach = planar_reach(at);
            const float mouth = metal::min(record.tie_radius, 0.39F * metal::min(pitch.x, pitch.y));
            const float seat = metal::clamp(record.tie_seat_radius > 0.0F ? record.tie_seat_radius : 0.55F * mouth, 0.12F * mouth, 0.93F * mouth);
            const float fill = metal::saturate(record.tie_fill);
            const float fill_level = record.tie_depth * (1.0F - fill);
            const float shoulder = record.tie_depth - metal::min(0.22F * record.tie_depth, 0.23F * seat);
            const float susceptibility = 0.13F + 0.35F * metal::saturate(record.fracture);
            const auto tie = [&](const float2 point, const float4 mark, const bool mean) -> Surface_moments {
                const auto disk = [&](const float r, const float2 offset = float2(0.0F)) -> Disc_moments {
                    const float area = M_PI_F * r * r / (pitch.x * pitch.y);
                    return mean ? Disc_moments{area, float2(0.0F), float2(0.25F * area * r * r)} : disc_moments(point - offset, at.dx.xy, at.dy.xy, r);
                };
                const auto cone = [&](const float2 radii, const float bottom, const float top) {
                    const float2 square = radii * radii;
                    const float2 transition = metal::saturate((float2(depth, metal::max(depth, fill_level)) - top) / (bottom - top));
                    const float2 edges = metal::mix(float2(square.x), float2(square.y), transition);
                    const Disc_moments open = disk(metal::sqrt(edges.x));
                    const Disc_moments floor = edges.x == edges.y ? open : disk(metal::sqrt(edges.y));
                    const float lift = (bottom - top) / (square.x - square.y);
                    const float2 slope = 2.0F * lift * (open.first - floor.first);
                    const float second = metal::fdim(open.radial_second(), floor.radial_second());
                    const float energy = 4.0F * lift * lift * second;
                    const float height = -lift * metal::max(0.0F, (edges.x - edges.y) * floor.area + metal::fma(edges.x, open.area - floor.area, -second));
                    return Surface_moments{float4(0.0F), float3(open.area, floor.area, 0.0F), slope, height, energy};
                };
                const Surface_moments taper = cone(float2(mouth, seat), shoulder, 0.0F);
                const Surface_moments sleeve = cone(seat * float2(0.69F, 0.51F), record.tie_depth, shoulder);
                const bool cone_open = depth <= shoulder;
                const bool floor_in_cone = metal::max(depth, fill_level) <= shoulder;
                const float coverage = metal::select(sleeve.coverage.x, taper.coverage.x, cone_open);
                const float floor = metal::select(sleeve.coverage.y, taper.coverage.y, floor_in_cone);
                const float shelf = float(cone_open && !floor_in_cone) * metal::fdim(taper.coverage.y, sleeve.coverage.x);
                const float4 wall_color = recessed(0.19F + 0.18F * mark.x);
                const float4 floor_color = recessed(metal::mix(0.72F, 0.44F, fill) + 0.18F * mark.x);
                const float4 color = coverage * wall_color + (floor + 0.55F * shelf) * (floor_color - wall_color);
                const Surface_moments construction{color, float3(coverage, floor, 0.0F), taper.slope + sleeve.slope, taper.height + sleeve.height, taper.energy + sleeve.energy};
                const auto chipped = [&]() -> Surface_moments {
                    const float radius = mouth * (0.09F + 0.12F * mark.y);
                    const float cap = metal::min(0.31F * record.tie_depth, 0.62F * radius);
                    const auto open = [&] {
                        const float opening = radius * metal::sqrt(1.0F - depth / cap);
                        const float2 center = (mouth + 0.26F * radius) * bearing(math_tau * mark.w);
                        return depression(disk(opening, center), opening, cap / (radius * radius), recessed(0.23F + 0.13F * mark.y));
                    };
                    return depth < cap ? open() : Surface_moments{};
                };
                const Surface_moments chip = mean || mark.z < susceptibility ? chipped() : Surface_moments{};
                return construction.cavity(chip * metal::select(1.0F, susceptibility, mean));
            };
            const auto site = [&](const float2 cell, const float2 local) {
                const float2 position = (local - 0.5F) * pitch;
                const float limit = 1.27F * mouth + reach;
                return metal::length_squared(position) < limit * limit ? tie(position, field.drawn(cell, 5U), false) : Surface_moments{};
            };
            const float aperture = reach / metal::min(pitch.x, pitch.y);
            return disc_population(at.point.xy / pitch, aperture, tie(float2(0.0F), float4(0.5F), true), site);
        };
        return record.tie_radius > 0.0F && record.tie_depth > depth && metal::all(record.ties > 0.0F) ? evaluated() : Surface_moments{};
    }

    static auto reveal(const float distance, const float2 steps, const float2 radius, const float gradient, const float period = 0.0F) -> float4 {
        const float2 span = metal::abs(steps);
        const auto mean = [&](const float width) {
            const float height = gradient * (radius.x - radius.y);
            return float4(2.0F * radius.x, height * (radius.x + radius.y), 0.0F, 2.0F * gradient * height) / width;
        };
        const auto walls = [&] {
#pragma METAL fp math_mode(safe)
            const float side = metal::select(1.0F, -1.0F, distance < 0.0F && metal::any(span > 0.0F));
            const auto at = [&](const float edge) { return box_positive(edge - side * distance, steps).xy; };
            const float2 outer = at(radius.x);
            const float2 opposite = at(-radius.x);
            const float2 right = outer - at(radius.y);
            const float2 left = at(-radius.y) - opposite;
            const float coverage = metal::saturate(outer.x - opposite.x);
            const float height = metal::clamp(right.y - left.y, 0.0F, coverage * (radius.x - radius.y));
            return float4(coverage, gradient * height, side * gradient * (left.x - right.x), gradient * gradient * (left.x + right.x));
        };
        const auto sampled = [&] { return 2.0F * (metal::abs(distance) + radius.x) <= metal::abs(span.x - span.y) ? mean(metal::max(span.x, span.y)) : walls(); };
        return period > 0.0F ? crossfade(detail_weight((span.x + span.y) / period), sampled, [&] { return mean(period); }) : sampled();
    }

    auto joint(const Material_field field, const Surface_location at, const float depth, const uint axis) const -> float4 {
        const float pitch = record.panel[axis];
        const float width = metal::min(record.joint_width, 0.49F * pitch);
        const float d = record.joint_depth;
        const float2 steps(at.dx[axis], at.dy[axis]);
        const float line = metal::floor(at.point[axis] / pitch + 0.5F);
        const float distance = metal::fma(-pitch, line, at.point[axis]);
        const auto evaluated = [&] {
            const uint along = 1U - axis;
            const float scale = metal::max(12.0F * width, 0.045F * record.panel[along]);
            const Surface_location edge{float3(at.point[along] / scale, line, 0.0F), float3(at.dx[along] / scale, float2(0.0F)), float3(at.dy[along] / scale, float2(0.0F))};
            const float3 marks = filtered_fbm(edge, {2.0F, 0.48F, 2.1F}, branch(field.finish.seed, 13U + axis));
            const float extent = metal::min(0.49F * pitch, width * (1.0F + 0.36F * marks.x));
            const float bottom = extent * metal::select(0.14F, 0.26F, d > 0.0F);
            const float gradient = -d / (extent - bottom);
            const float open = metal::max(bottom, extent - metal::max(0.0F, safe_div(depth, -gradient)));
            const float3 location = float3(distance, steps) - 0.31F * width * marks;
            return open > bottom ? reveal(location.x, location.yz, float2(open, bottom), gradient, pitch) : float4(0.0F);
        };
        const bool visible = d > 0.0F ? depth < d : depth <= 0.0F && d < 0.0F;
        const float span = planar_span(at)[axis];
        return width > 0.0F && visible && (span > 0.25F * pitch || metal::abs(distance) <= 1.6F * width + 0.5F * span) ? evaluated() : float4(0.0F);
    }

    auto facing(const Material_field field, const Surface_location at, const metal::float2x2 board) const -> float4 {
        const bool cut_stock = record.saw_spacing > 0.0F && record.saw_depth != 0.0F;
        const auto evaluated = [&] {
            const float width = record.board_width;
            const float length = record.board_length > 0.0F ? record.board_length : 9.0F * width;
            const auto site = metal::float3x3(float3(board[0], 0.0F), float3(board[1], 0.0F), float3(0.0F)) * at;
            const float y = site.point.y / width;
            const float row = metal::floor(y);
            const auto edges = [&](const float r) {
                const float offset = field.drawn(float2(r, 0.0F), 10U).x;
                const float u = site.point.x / length + offset;
                const float index = metal::floor(u);
                const auto boundary = [&](const float col) { return col + 0.22F * (field.drawn(float2(col, r), 11U).y - 0.5F); };
                const float col = index + float(u >= boundary(index + 1.0F)) - float(u < boundary(index));
                const float start = boundary(col);
                const float end = boundary(col + 1.0F);
                return float3(col, (u - start) * length, (end - start) * length);
            };
            const float3 plank = edges(row);
            const float2 cell(plank.x, row);
            const float2 point(plank.y, (y - row) * width);
            const float2 reverse(plank.z, width);
            const bool2 far = point >= 0.5F * reverse;
            const float2 side = metal::select(float2(-1.0F), float2(1.0F), far);
            const float2 distance = metal::min(point, reverse - point);
            const float4 stock = field.drawn(cell, 12U);
            const float2 bounded(metal::min(plank.z, 2.8F * width), width);
            const float2 grain_scale = float2(1.0F, 53.0F) / bounded;
            const uint id = branch(field.finish.seed, as_type<uint>(stock.w));
            const Surface_location plank_site{float3(point, 0.0F), site.dx, site.dy};
            const float3 contact = filtered_fbm(plank_site * float3(float2(1.0F, 1.8F) / bounded, 0.0F), {2.0F, 0.47F, 2.3F}, id);
            const float attached = metal::smoothstep(-0.39F, 0.29F, contact.x + 0.32F * (stock.x - 0.5F));
            const auto transfer = [&] {
                const float4 knot_mark = field.drawn(cell, 16U);
                const float2 stretch(4.2F / plank.z, 2.9F / width);
                const float2 knot = (point - float2((0.18F + 0.64F * knot_mark.x) * plank.z, knot_mark.y * width)) * stretch;
                const float twist = 0.102F * width * metal::exp2(-metal::length_squared(knot)) * float(knot_mark.w < 0.43F);
                const float warp = twist * knot.y + 0.062F * width * contact.x;
                const float2 gradient = twist * (float2(0.0F, stretch.y) - (2.0F * M_LN2_F * knot.y) * knot * stretch);
                const float2 slope = site.differential(float3(gradient, 0.0F)) + 0.062F * width * contact.yz;
                const float3 across(0.0F, 1.0F, 0.0F);
                const auto wool = Surface_location{plank_site.point + warp * across, site.dx + slope.x * across, site.dy + slope.y * across} * float3(grain_scale, 0.0F);
                const float3 grain = filtered_fbm(wool, {2.0F, 0.48F, 2.44F}, branch(id, 3U));
                const float2 direction(1.0F, 0.37F + 0.58F * (stock.y - 0.5F));
                const auto saw = [&] {
                    const float spacing = record.saw_spacing * (0.92F + 0.18F * stock.x);
                    const float arc = 0.14F * point.y * point.y / width + 0.36F * record.saw_spacing * contact.x;
                    const float phase = (metal::dot(point, direction) + arc) / spacing;
                    const float2 bearing = direction + float2(0.0F, 0.28F * point.y / width);
                    const float2 steps = (site.differential(float3(bearing, 0.0F)) + 0.36F * record.saw_spacing * contact.yz) / spacing;
                    return float3(Band_profile{0.11F}(phase, steps).y, spacing, metal::length(steps));
                };
                const float3 kerf = cut_stock ? saw() : float3(0.0F);
                const float cut = record.saw_depth * kerf.x * metal::smoothstep(0.37F, 0.8F, attached);
                const float retained = detail_weight(wool.footprint());
                const float slope_scale = record.board_relief * grain_scale.y;
                const float blade = safe_div(record.saw_depth, kerf.y);
                const float variance = 0.42F * slope_scale * slope_scale * (1.0F - retained * retained) + blade * blade * kerf.x * (1.0F - detail_weight(kerf.z));
                return float3(record.board_relief * grain.x + cut, grain.x, variance);
            };
            const float visible = detail_weight(site.footprint() / metal::min(width, plank.z));
            const float3 wood = visible > 0.0F && (record.board_relief != 0.0F || cut_stock || record.board_contact != 0.0F) ? transfer() : float3(0.0F);
            const float2 xsteps(site.dx.x, site.dy.x);
            const float2 ysteps(site.dx.y, site.dy.y);
            const float joint_width = metal::max(0.0F, metal::min(record.board_joint_width, 0.14F * metal::min(width, plank.z)));
            const auto seam = [&](const float signed_distance, const float2 steps) {
                const float taper = joint_width * (0.29F + 0.42F * attached);
                return metal::abs(signed_distance) < joint_width + 0.5F * (metal::abs(steps.x) + metal::abs(steps.y)) && joint_width > 0.0F
                           ? reveal(signed_distance, steps, float2(joint_width, taper), 0.24F * attached)
                           : float4(0.0F);
            };
            const float4 butt = seam(distance.x * side.x, xsteps);
            const float4 lap = seam(distance.y * side.y, ysteps);
            const auto lippage = [&] {
                const float next_row = row + side.y;
                const float bx = field.drawn(float2(plank.x + side.x, row), 12U).x;
                const float by = field.drawn(float2(edges(next_row).x, next_row), 12U).x;
                const float2 blend(box_positive(-distance.x, xsteps).x, box_positive(-distance.y, ysteps).x);
                return record.board_lift * (stock.x - 0.5F + metal::dot(float2(bx, by) - stock.x, blend * float2(1.0F - blend.y, 1.0F)));
            };
            const float step = record.board_lift != 0.0F && visible > 0.0F ? lippage() : 0.0F;
            const float gain = attached * (0.48F + 0.52F * stock.w);
            const float optical = record.board_contact * (0.35F * (stock.x - 0.5F) + 0.42F * (attached - 0.5F) + 0.23F * wood.y);
            return visible * float4(step + gain * wood.x + metal::max(butt.y, lap.y), optical, gain, gain * gain * wood.z + butt.w + lap.w);
        };
        const bool active = record.board_relief != 0.0F || record.board_joint_width > 0.0F || record.board_lift != 0.0F || record.board_contact != 0.0F || cut_stock;
        return active && record.board_width > 0.0F ? evaluated() : float4(0.0F);
    }

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float grain_pitch = record.aggregate_pitch > 0.0F ? record.aggregate_pitch : 0.0042F;
        const float2 sizes = size_range(record.aggregate_sizes, grain_pitch * float2(0.19F, 0.43F));
        const float paste_scale = record.paste_scale > 0.0F ? record.paste_scale : 0.0012F;
        const float matrix_scale = record.matrix_scale > 0.0F ? record.matrix_scale : 0.052F;
        const float contrast = metal::max(0.0F, record.paste_contrast);
        const float2 fiber = bearing(record.board_angle);
        const auto board = metal::transpose(rotation(fiber));
        const float4 lining = facing(field, at, board);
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
        const float coarse = 0.69F * loading;
        const float fine = (loading - coarse) / (1.0F - coarse);
        const float cover = metal::max(0.0F, record.aggregate_cover);
        const metal::array<Aggregate_stock, 2> grades{
            Aggregate_stock::graded(sizes, Aggregate_stock::intensity(coarse), metal::max(sizes.y, grain_pitch), 0.55F, cover, float2(6.0F * grain_pitch, 0.6F), branch(field.finish.seed, 9U), 1U),
            Aggregate_stock::graded(
                0.22F * sizes, Aggregate_stock::intensity(fine), metal::max(0.22F * sizes.y, 0.27F * grain_pitch), 0.55F, cover, float2(1.62F * grain_pitch, 0.6F), branch(field.finish.seed, 21U), 0U)
        };
        const float4 light = metal::mix(record.base, float4(record.aggregate_light.rgb, record.base.a), record.aggregate_light.a);
        const float4 dark = metal::mix(record.base, float4(record.aggregate_dark.rgb, record.base.a), record.aggregate_dark.a);
        const auto aggregate_tone = [&](const uint grade, const float mark) { return premultiply(metal::mix(metal::mix(dark, light, mark), record.base, 0.48F * float(grade != 0U))); };
        const auto aggregate_color = [&](const uint grade, const float4 mark, const float3 point, const float width, const float rind) {
            const float mineral = filtered_gradient(point * 5.0F + 11.0F * mark.xyz, 5.0F * width, branch(grades[grade].seed, 13U));
            return aggregate_tone(grade, mark.x) * float4(float3(1.0F + 0.23F * mineral - 0.11F * rind), 1.0F);
        };
        const auto aggregate_mean = [&](const uint grade) { return aggregate_tone(grade, 0.5F); };
        const auto stone = aggregate_section(grades, stock_at, float2(wash_clearance, fracture), record.aggregate_relief * (0.22F - 0.16F * lapped), aggregate_color, aggregate_mean);
        const float mineral = metal::saturate(stone.coverage.x + stone.coverage.y);
        const float pullout = metal::saturate(stone.coverage.z);
        const Surface_moments pores = air(field, paste_at, board) * metal::saturate(1.0F - mineral - pullout);
        const float porosity = metal::saturate(pores.coverage.x + pullout);
        const float binder = metal::saturate(1.0F - mineral - porosity);
        const Surface_moments tie = ties(field, at, depth);
        const float4 joint_x = joint(field, at, depth, 0U);
        const float4 joint_y = joint(field, at, depth, 1U);
        const bool x_deeper = metal::abs(joint_x.y) * joint_y.x >= metal::abs(joint_y.y) * joint_x.x;
        const float2 overlap = x_deeper ? float2(1.0F, 1.0F - joint_x.x) : float2(1.0F - joint_y.x, 1.0F);
        const float4 seam = overlap.x * joint_x + overlap.y * joint_y;
        const float untied = 1.0F - tie.coverage.x;
        const float joint_area = untied * seam.x;
        const float solid_share = untied * (1.0F - seam.x);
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
            const auto leak = [&](const float2 id) {
                const float4 mark = field.drawn(id, 8U);
                const float2 source = (id + float2(mark.x, mark.y > 0.82F ? 0.5F : 0.0F)) * record.panel;
                const float2 path = (runoff * (at.point.xy - source)) / scale;
                const float spread = 0.04F + 0.11F * metal::max(0.0F, path.x);
                const float drift = 0.16F * matrix.x * metal::saturate(path.x);
                const float downstream = metal::smoothstep(-0.06F, 0.08F, path.x) * metal::exp2(-2.4F * metal::max(0.0F, path.x));
                const float width = spread + planar_width(at) / scale;
                return mark.z * downstream * (spread / width) * metal::exp2(-metal::powr(metal::abs((path.y + drift) / width), 1.3F));
            };
            const float2 upstream = metal::sign(fall) * metal::select(float2(0.0F, 1.0F), float2(1.0F, 0.0F), metal::abs(fall.x) >= metal::abs(fall.y));
            const float source = metal::max(leak(panel), leak(panel - upstream));
            return metal::saturate(source + 0.22F * tie.coverage.x + 0.27F * seam.x) * retains;
        };
        const float stain = record.stain_strength > 0.0F ? deposition() : 0.0F;
        const float pigment_share = metal::saturate(stain * record.stain_strength);
        const float3 density = 1.0F + float3(1.07F, 1.0F, 0.92F) * contrast * (0.83F * matrix.x + 0.38F * paste.x) + contact_tone;
        const float4 paste_color = metal::mix(premultiply(record.base) * float4(metal::max(float3(0.0F), density), 1.0F), premultiply(record.stain), pigment_share);
        const float4 stone_color = metal::mix(stone.pigment, premultiply(record.stain, mineral), 0.23F * pigment_share);
        const float4 pore_color = pores.pigment + pullout * recessed(0.41F);
        const float4 face = binder * paste_color + stone_color + pore_color;
        const float seam_mix = 0.34F * metal::saturate(safe_div(metal::abs(seam.y), metal::abs(record.joint_depth)));
        const float4 color = solid_share * face + joint_area * paste_color + untied * seam_mix * (premultiply(record.recess) - paste_color) + tie.pigment;
        const float paste_relief = record.paste_relief * (1.0F - 0.78F * lapped + 0.34F * wash + 0.62F * fracture);
        const float paste_height = binder * (form_height + paste_relief * (paste.x + 0.23F * matrix.x));
        const float height = -removal_depth + solid_share * (paste_height + stone.height + pores.height) + untied * seam.y + tie.height;
        const float retained = detail_weight(stock_at.footprint() / paste_scale);
        const float micro_slope = paste_relief / paste_scale;
        const float micro = micro_slope * micro_slope * (1.0F - retained * retained) * binder;
        const float2 pore_slope = (metal::transpose(surface_axes(stock_at)) * float3(pores.slope, 0.0F)).xy;
        const float variance = metal::fdim(stone.energy + pores.energy, metal::length_squared(stone.slope + pore_slope));
        const float2 edge_slope = tie.slope + untied * overlap * float2(joint_x.z, joint_y.z);
        const float edge_variance = metal::fdim(untied * seam.w + tie.energy, metal::length_squared(edge_slope));
        const float unresolved = solid_share * (variance + micro + retains * retains * lining.w) + edge_variance;
        const float paste_response = 0.26F * matrix.x + 0.17F * paste.x - 0.12F * contact_tone + 0.08F * pigment_share;
        const float paste_roughness = metal::saturate(field.finish.roughness * (1.0F - 0.30F * lapped) + 0.13F * fracture + 0.08F * wash + paste_response);
        const float mineral_roughness = metal::saturate(record.aggregate_roughness + 0.14F * fracture + 0.075F * wash);
        const float cavity_roughness = metal::min(1.0F, 0.73F + 0.19F * fracture);
        const float tie_roughness = metal::mix(0.78F, 0.61F, metal::saturate(record.tie_fill));
        const float4 phases = roughness_variance(float4(paste_roughness, mineral_roughness, cavity_roughness, tie_roughness));
        const float4 shares(solid_share * binder + joint_area, solid_share * stone.coverage.x, solid_share * porosity, tie.coverage.x);
        const float grit = metal::saturate(metal::mix(paste_roughness, mineral_roughness, 0.4F) + 0.08F * wash);
        const float roughness = variance_roughness(metal::dot(phases, shares) + solid_share * stone.coverage.y * roughness_variance(grit) + unresolved);
        const float facing_slope = safe_div(53.0F * metal::abs(record.board_relief), record.board_width) + safe_div(metal::abs(record.saw_depth), record.saw_spacing);
        const float imprint = (1.0F - lapped) * retains * solid_share * binder * lining.z * (1.0F - metal::exp2(-8.0F * metal::max(0.0F, facing_slope)));
        return field.built(unpremultiply(color), height, roughness, float4(stain, shares.zw, joint_area), axial_moment(fiber), imprint);
    }
};

#endif
