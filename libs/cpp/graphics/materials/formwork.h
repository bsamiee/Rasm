#pragma once

#ifdef __METAL_VERSION__

#include "graphics/materials/aggregate.h"
#include "graphics/materials/grains.h"
#include "graphics/materials/profiles.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Formwork {
    const shader_concrete& record;

    auto recessed(const float tint) const -> float4 { return metal::mix(premultiply(record.base), premultiply(record.recess), tint); }

    auto ties(const Material_field field, const Surface_location at, const float depth) const -> Surface_moments {
        const auto evaluated = [&] {
            const float2 pitch = record.panel / record.ties;
            const auto footprint = chart_footprint(at) / pitch;
            const float reach = chart_footprint(at).reach();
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
                        return Surface_moments::depression(disk(opening, center), opening, cap / (radius * radius), recessed(0.23F + 0.13F * mark.y));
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
            return disc_population(footprint, Surface_moments{}, site, [&] { return tie(float2(0.0F), float4(0.5F), true); });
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
        const float span = at.span().xy[axis];
        return width > 0.0F && visible && (span > 0.25F * pitch || metal::abs(distance) <= 1.6F * width + 0.5F * span) ? evaluated() : float4(0.0F);
    }

    auto joints(const Material_field field, const Surface_location at, const float depth) const -> Surface_moments {
        const float4 x = joint(field, at, depth, 0U);
        const float4 y = joint(field, at, depth, 1U);
        const bool first = metal::abs(x.y) * y.x >= metal::abs(y.y) * x.x;
        const float2 share = first ? float2(1.0F, 1.0F - x.x) : float2(1.0F - y.x, 1.0F);
        const float4 unioned = share.x * x + share.y * y;
        return {float4(0.0F), float3(unioned.x, 0.0F, 0.0F), share * float2(x.z, y.z), unioned.y, unioned.w};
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
};

#endif
