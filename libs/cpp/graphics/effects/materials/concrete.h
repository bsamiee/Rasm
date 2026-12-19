#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/aggregate.h"

struct Concrete {
    shader_concrete record;

    struct Moments {
        float4 pigment;
        float3 surface;
        float2 slope;
        float energy;

        auto operator+(const Moments other) const -> Moments { return {pigment + other.pigment, surface + other.surface, slope + other.slope, energy + other.energy}; }

        auto operator*(const float share) const -> Moments { return {pigment * share, surface * share, slope * share, energy * share}; }

        auto cavity(const Moments other) const -> Moments {
            const bool deeper = surface.y * other.surface.x <= other.surface.y * surface.x;
            return deeper ? *this + other * (1.0F - surface.x) : other + *this * (1.0F - other.surface.x);
        }
    };

    struct Disc {
        float area;
        float2 first;
        float2 squares;

        auto operator+(const Disc other) const -> Disc { return {area + other.area, first + other.first, squares + other.squares}; }

        auto operator*(const float weight) const -> Disc { return {area * weight, first * weight, squares * weight}; }

        auto radial_second() const -> float { return squares.x + squares.y; }
    };

    static auto chart(const Surface_location at, const metal::float2x2 frame, const float2 scale) -> Surface_location {
        return {float3((frame * at.point.xy) * scale, 0.0F), float3((frame * at.dx.xy) * scale, 0.0F), float3((frame * at.dy.xy) * scale, 0.0F)};
    }

    static auto radial(const float2 point, const float2 dx, const float2 dy, const float radius) -> Disc {
        const float2 p = point / radius;
        const float2 x = dx / radius;
        const float2 y = dy / radius;
        const float2 lengths(metal::length_squared(x), metal::length_squared(y));
        const float extent = 0.5F * metal::dot(metal::sqrt(lengths), float2(1.0F));
        const float distance = metal::length(p);
        const float det = wedge(x, y);
        const auto line = [&]() -> Disc {
            const float2 axis = metal::select(y, x, lengths.x >= lengths.y);
            const float norm = metal::max(lengths.x, lengths.y);
            const float center = -safe_div(metal::dot(p, axis), norm);
            const float chord_radius = metal::sqrt(metal::max(0.0F, safe_div(1.0F - metal::length_squared(p + center * axis), norm)));
            const float2 ends = metal::clamp(center + chord_radius * float2(-1.0F, 1.0F), -0.5F, 0.5F);
            const float width = ends.y - ends.x;
            const float2 mean = p + 0.5F * (ends.x + ends.y) * axis;
            return {width, width * mean, width * (mean * mean + axis * axis * (width * width / 12.0F))};
        };
        const auto rectangle = [&] {
            const auto edge = [&](const float2 a, const float2 b) {
                const float2 axis = b - a;
                const float norm = metal::length_squared(axis);
                const float center = -metal::dot(a, axis) / norm;
                const float chord_radius = metal::sqrt(metal::max(0.0F, (1.0F - metal::length_squared(a + center * axis)) / norm));
                const float2 interval = metal::saturate(center + chord_radius * float2(-1.0F, 1.0F));
                const float2 first = a + interval.x * axis;
                const float2 last = a + interval.y * axis;
                const auto arc = [&](const float2 start, const float2 end) -> Disc {
                    const float angle = metal::precise::atan2(wedge(start, end), metal::dot(start, end));
                    const float2 start_direction = safe_normalize(start);
                    const float2 end_direction = safe_normalize(end);
                    const float2 chord = end_direction - start_direction;
                    const float anisotropy = end_direction.x * end_direction.y - start_direction.x * start_direction.y;
                    return {0.5F * angle, float2(chord.y, -chord.x) / 3.0F, 0.125F * (angle + anisotropy * float2(1.0F, -1.0F))};
                };
                const Disc chord{0.5F, (first + last) / 6.0F, (first * first + first * last + last * last) / 12.0F};
                return arc(a, first) + chord * wedge(first, last) + arc(last, b);
            };
            const float2 a = p - 0.5F * (x + y);
            const float2 b = a + x;
            const float2 c = p + 0.5F * (x + y);
            const float2 d = a + y;
            const bool enclosed = metal::abs(wedge(p, y)) + metal::sqrt(lengths.y) <= 0.5F * metal::abs(det) && metal::abs(wedge(x, p)) + metal::sqrt(lengths.x) <= 0.5F * metal::abs(det);
            return enclosed ? Disc{M_PI_F, float2(0.0F), float2(0.25F * M_PI_F)} * (1.0F / metal::abs(det)) : (edge(a, b) + edge(b, c) + edge(c, d) + edge(d, a)) * (1.0F / det);
        };
        const auto boundary = [&] {
            const float area = metal::abs(det);
            const bool narrow = area <= 0.01F * metal::max(lengths.x, lengths.y);
            const auto local = [&]() -> Disc {
                const float3 spot = disc_integral(p, 1.0F, metal::sqrt(area * M_1_PI_F));
                const float2 direction = safe_normalize(p);
                return {spot.x, p * spot.y, spot.z * direction * direction};
            };
            return narrow ? line() : area < 0x1p-12F ? local() : rectangle();
        };
        const Disc inside{1.0F, p, p * p + (x * x + y * y) / 12.0F};
        const Disc filtered = distance + extent <= 1.0F ? inside : distance - extent < 1.0F ? boundary() : Disc{};
        const float area = metal::saturate(filtered.area);
        const float2 squares = metal::max(filtered.squares, 0.0F);
        const float mass = safe_div(metal::min(area, squares.x + squares.y), squares.x + squares.y);
        return {area, filtered.first * radius, (mass * radius * radius) * squares};
    }

    auto air(const Material_field field, const Surface_location at, const metal::float2x2 board) const -> Moments {
        const auto evaluated = [&]() -> Moments {
            const float2 nominal = metal::any(record.pore_sizes > 0.0F) ? record.pore_sizes : record.pore_pitch * float2(0.06F, 0.19F);
            const float2 sizes = metal::max(float2(0.0F), float2(metal::min(nominal.x, nominal.y), metal::max(nominal.x, nominal.y)));
            const float pitch = metal::max(record.pore_pitch, 2.0F * sizes.y);
            const float reach = 0.5F * (metal::length(at.dx.xy) + metal::length(at.dy.xy));
            const float aspect = record.pore_aspect > 0.0F ? metal::min(record.pore_aspect, 1.0F) : 1.0F;
            const float clustering = metal::saturate(record.pore_clustering);
            const float depth = at.point.z;
            const auto intensity = [&](const float2 point, const float width) {
                const float2 place = (board * point) / (pitch * float2(8.4F, 4.7F));
                const float variation = clustering > 0.0F ? filtered_gradient(place, width / (4.7F * pitch), branch(field.finish.seed, 7U)) : 0.0F;
                return metal::saturate(record.pore_density) * metal::max(0.12F, 1.0F + 3.2F * clustering * variation);
            };
            const auto floor_color = [&](const float tone) { return metal::mix(record.base, record.recess, 0.14F + 0.38F * tone); };
            const auto population = [&](const bool formed) {
                const float power = metal::select(3.0F, 2.35F, formed);
                const auto radius_at = [&](const float mark) { return metal::mix(sizes.x, sizes.y, metal::powr(mark, power)); };
                const auto body = [&](const float2 point, const float radius, const float cap, const float thin, const float angle, const float center_z, const float4 pigment) -> Moments {
                    const float relative = (depth - center_z) / cap;
                    const float opening = 1.0F - metal::abs(relative);
                    const auto open = [&]() -> Moments {
                        const auto orient = metal::transpose(rotation(angle));
                        const float2 stretch(1.0F, 1.0F / thin);
                        const float2 p = (orient * point) * stretch;
                        const float2 x = (orient * at.dx.xy) * stretch;
                        const float2 y = (orient * at.dy.xy) * stretch;
                        const float r = radius * metal::sqrt(opening);
                        const float2 shift = (0.5F * metal::sign(relative) / metal::max(cap * opening, metal::length(float2(at.dx.z, at.dy.z)))) * float2(at.dx.z, at.dy.z);
                        const Disc disk = radial(p, x + shift.x * p, y + shift.y * p, r);
                        const float lift = cap / (radius * radius);
                        const float signed_height = -lift * metal::max(0.0F, r * r * disk.area - disk.radial_second());
                        const float2 slope = (2.0F * lift) * ((disk.first * stretch) * orient);
                        const float energy = 4.0F * lift * lift * metal::dot(disk.squares, stretch * stretch);
                        return {pigment * disk.area, float3(disk.area, signed_height, 0.0F), slope, energy};
                    };
                    return opening > 0.0F && metal::length_squared(point) < (radius + reach) * (radius + reach) ? open() : Moments{};
                };
                const auto candidate = [&](const float2 cell, const float layer, const uint stream) -> Moments {
                    const uint key = branch(stream, as_type<uint>(layer));
                    const float4 draw = field.drawn(cell, key);
                    const float2 center = (cell + draw.xy) * pitch;
                    const float2 point = at.point.xy - center;
                    const float radius = radius_at(draw.z);
                    const float bound = radius + reach;
                    const auto accepted = [&]() -> Moments {
                        const float4 shape = field.drawn(cell, branch(key, 1U));
                        const float cap = metal::min(record.pore_depth, radius * metal::mix(0.42F, 1.12F, shape.z));
                        const float thin = metal::mix(aspect, 1.0F, shape.x * shape.x);
                        const float angle = 2.0F * M_PI_F * shape.w;
                        const float z = metal::select((layer + shape.y) * pitch, -0.28F * cap * shape.y, formed);
                        const float4 pigment = floor_color(field.drawn(cell, branch(key, 2U)).x);
                        const Moments main = formed || z >= cap ? body(point, radius, cap, thin, angle, z, pigment) : Moments{};
                        const float2 offset = 0.61F * radius * bearing(angle + M_PI_2_F * shape.x);
                        const bool paired = formed && draw.z > 0.6F && shape.y < 0.35F * clustering;
                        const Moments lobe = paired ? body(point - offset, 0.55F * radius, 0.68F * cap, thin, angle + 0.6F, z, pigment) : Moments{};
                        return main.cavity(lobe);
                    };
                    const float rate = metal::select(0.24F, 0.5F, formed);
                    return radius > 0.0F && metal::length_squared(point) < 1.35F * bound * bound && draw.w < rate * intensity(center, 0.0F) ? accepted() : Moments{};
                };
                const auto resolved = [&] {
                    const float2 cell = metal::floor(at.point.xy / pitch);
                    const float2 local = at.point.xy / pitch - cell;
                    const float boundary = depth / pitch;
                    const float layer = metal::floor(boundary);
                    const float neighbor = layer + metal::select(-1.0F, 1.0F, boundary - layer >= 0.5F);
                    const float bound = (1.16F * sizes.y + reach) / pitch;
                    const auto sample = [&](const uint index) -> Moments {
                        const float2 offset = float2(index % 3U, index / 3U) - 1.0F;
                        const float2 place = local - offset;
                        const float2 outside = metal::max(metal::max(-place, place - 1.0F), 0.0F);
                        const auto nearby = [&] {
                            const float first = metal::select(layer, 0.0F, formed);
                            const float second = metal::select(neighbor, 0.0F, formed);
                            const uint stream = metal::select(37U, 7U, formed);
                            const Moments primary = candidate(cell + offset, first, stream);
                            const Moments secondary = candidate(cell + offset, second, metal::select(stream, branch(stream, 9U), formed));
                            return primary.cavity(secondary);
                        };
                        return metal::length_squared(outside) <= bound * bound ? nearby() : Moments{};
                    };
                    return fold(0U, 9U, 1U, Moments{}, [&](const uint index, const Moments held) { return held.cavity(sample(index)); });
                };
                const auto unresolved = [&] {
                    constexpr uint samples = 6U;
                    const float count = float(samples);
                    const float thin = metal::mix(aspect, 1.0F, 1.0F / 3.0F);
                    const float fraction = intensity(at.point.xy, reach) * metal::select(0.24F, 1.0F, formed) / count;
                    const auto averaged = [&](const uint index) -> Moments {
                        const float mark = (float(index) + 0.5F) / count;
                        const float radius = radius_at(mark);
                        const float cap = metal::min(record.pore_depth, radius * metal::mix(0.42F, 1.12F, mark));
                        const float depth_ratio = safe_div(depth, cap);
                        const float skin = metal::saturate(0.86F - depth_ratio);
                        const float enter = metal::saturate(depth_ratio);
                        const float leave = metal::saturate(2.0F - depth_ratio);
                        const float2 bulk =
                            (cap / pitch)
                            * metal::select(float2(enter * enter / 2.0F, enter * enter * enter / 3.0F), (2.0F - leave * leave * float2(1.0F, leave)) / float2(2.0F, 3.0F), depth_ratio > 1.0F);
                        const float2 opening = metal::select(bulk, float2(skin, skin * skin), formed);
                        const float amount = M_PI_F * thin * radius * radius / (pitch * pitch) * fraction;
                        const float area = amount * opening.x;
                        const float second = amount * opening.y;
                        const float slope = safe_div(cap, radius);
                        return {floor_color(0.5F) * area, float3(area, -0.5F * cap * second, 0.0F), float2(0.0F), second * slope * slope * (1.0F + 1.0F / (thin * thin))};
                    };
                    return fold(0U, samples, 1U, Moments{}, [&](const uint index, const Moments held) { return held + averaged(index); });
                };
                const float detail = detail_weight(reach / (pitch - 1.16F * sizes.y));
                const Moments fine = detail > 0.0F ? resolved() : Moments{};
                const Moments coarse = detail < 1.0F ? unresolved() : Moments{};
                return fine * detail + coarse * (1.0F - detail);
            };
            const Moments skin = depth < metal::min(record.pore_depth, 1.12F * sizes.y) ? population(true) : Moments{};
            const Moments bulk = depth > 0.0F ? population(false) : Moments{};
            return skin.cavity(bulk);
        };
        return record.pore_density > 0.0F && record.pore_depth > 0.0F && record.pore_pitch > 0.0F ? evaluated() : Moments{};
    }

    auto ties(const Material_field field, const Surface_location at, const float depth) const -> Moments {
        const auto evaluated = [&] {
            const float2 pitch = record.panel / record.ties;
            const float reach = 0.5F * (metal::length(at.dx.xy) + metal::length(at.dy.xy));
            const float mouth = metal::min(record.tie_radius, 0.39F * metal::min(pitch.x, pitch.y));
            const float seat = metal::clamp(record.tie_seat_radius > 0.0F ? record.tie_seat_radius : 0.55F * mouth, 0.12F * mouth, 0.93F * mouth);
            const float fill = metal::saturate(record.tie_fill);
            const float fill_level = record.tie_depth * (1.0F - fill);
            const float shoulder = record.tie_depth - metal::min(0.22F * record.tie_depth, 0.23F * seat);
            const float susceptibility = 0.13F + 0.35F * metal::saturate(record.fracture);
            const auto tie = [&](const float2 point, const float4 mark, const bool mean) -> Moments {
                const auto disk = [&](const float r, const float2 offset = float2(0.0F)) -> Disc {
                    const float area = M_PI_F * r * r / (pitch.x * pitch.y);
                    return mean ? Disc{area, float2(0.0F), float2(0.25F * area * r * r)} : radial(point - offset, at.dx.xy, at.dy.xy, r);
                };
                const auto cone = [&](const float2 radii, const float bottom, const float top) {
                    const float2 square = radii * radii;
                    const float2 transition = metal::saturate((float2(depth, metal::max(depth, fill_level)) - top) / (bottom - top));
                    const float2 edges = metal::mix(float2(square.x), float2(square.y), transition);
                    const Disc open = disk(metal::sqrt(edges.x));
                    const Disc floor = disk(metal::sqrt(edges.y));
                    const float lift = (bottom - top) / (square.x - square.y);
                    const float2 slope = 2.0F * lift * (open.first - floor.first);
                    const float energy = 4.0F * lift * lift * metal::max(0.0F, open.radial_second() - floor.radial_second());
                    const float height = -lift * metal::max(0.0F, edges.x * open.area - edges.y * floor.area - open.radial_second() + floor.radial_second());
                    return Moments{float4(0.0F), float3(open.area, height, floor.area), slope, energy};
                };
                const Moments taper = cone(float2(mouth, seat), shoulder, 0.0F);
                const Moments sleeve = cone(seat * float2(0.69F, 0.51F), record.tie_depth, shoulder);
                const bool cone_open = depth <= shoulder;
                const bool floor_in_cone = metal::max(depth, fill_level) <= shoulder;
                const float coverage = metal::select(sleeve.surface.x, taper.surface.x, cone_open);
                const float floor = metal::select(sleeve.surface.z, taper.surface.z, floor_in_cone);
                const float shelf = float(cone_open && !floor_in_cone) * metal::max(0.0F, taper.surface.z - sleeve.surface.x);
                const float4 wall_color = metal::mix(record.base, record.recess, 0.19F + 0.18F * mark.x);
                const float4 floor_color = metal::mix(record.base, record.recess, metal::mix(0.72F, 0.44F, fill) + 0.18F * mark.x);
                const float4 color = wall_color * (coverage - shelf - floor) + metal::mix(wall_color, floor_color, 0.55F) * shelf + floor_color * floor;
                const Moments construction{color, float3(coverage, taper.surface.y + sleeve.surface.y, floor), taper.slope + sleeve.slope, taper.energy + sleeve.energy};
                const auto chipped = [&]() -> Moments {
                    const float radius = mouth * (0.09F + 0.12F * mark.y);
                    const float cap = metal::min(0.31F * record.tie_depth, 0.62F * radius);
                    const auto open = [&] {
                        const float opening = radius * metal::sqrt(1.0F - depth / cap);
                        const float2 center = (mouth + 0.26F * radius) * bearing((2.0F * M_PI_F) * mark.w);
                        const Disc scar = disk(opening, center);
                        const float lift = cap / (radius * radius);
                        const float height = -lift * metal::max(0.0F, (opening * opening) * scar.area - scar.radial_second());
                        const float4 pigment = metal::mix(record.base, record.recess, 0.23F + 0.13F * mark.y);
                        return Moments{scar.area * pigment, float3(scar.area, height, 0.0F), (2.0F * lift) * scar.first, (4.0F * lift * lift) * scar.radial_second()};
                    };
                    return depth < cap ? open() : Moments{};
                };
                const Moments chip = mean || mark.z < susceptibility ? chipped() : Moments{};
                return construction.cavity(chip * metal::select(1.0F, susceptibility, mean));
            };
            const auto site = [&](const float2 cell, const float2 local) {
                const float2 position = (local - 0.5F) * pitch;
                const float limit = 1.27F * mouth + reach;
                return metal::length_squared(position) < limit * limit ? tie(position, field.drawn(cell, 5U), false) : Moments{};
            };
            const float aperture = reach / metal::min(pitch.x, pitch.y);
            return disc_population(at.point.xy / pitch, aperture, tie(float2(0.0F), float4(0.5F), true), site);
        };
        return record.tie_radius > 0.0F && record.tie_depth > depth && metal::all(record.ties > 0.0F) ? evaluated() : Moments{};
    }

    static auto reveal(const float distance, const float2 steps, const float2 radius, const float gradient) -> float4 {
        const float2 span = metal::abs(steps);
        const float wide = metal::max(span.x, span.y);
        const float narrow = metal::min(span.x, span.y);
        const float2 edge = 0.5F * float2(wide + narrow, wide - narrow);
        const auto ramp = [&](const float x) {
            const auto primitive = [](const float t) { return metal::max(0.0F, t) * metal::max(0.0F, t); };
            const auto area = [&] {
                const float2 clipped = metal::max(0.0F, x + float2(0.5F, -0.5F) * wide);
                const float linear = 0.5F * (clipped.x - clipped.y) * (clipped.x + clipped.y) / wide;
                const auto second = [&](const float t) { return metal::max(0.0F, t) * primitive(t); };
                return narrow < 0.004F * wide ? linear : (second(x + edge.x) - second(x + edge.y) - second(x - edge.y) + second(x - edge.x)) / (6.0F * wide * narrow);
            };
            return x >= edge.x ? x : x <= -edge.x ? 0.0F : area();
        };
        const auto left = [&](const float x) { return footprint_half_plane(distance - x, steps); };
        const float coverage = left(radius.x) - left(-radius.x);
        const float left_wall = left(-radius.y) - left(-radius.x);
        const float right_wall = left(radius.x) - left(radius.y);
        const float height = gradient * (ramp(distance + radius.x) - ramp(distance + radius.y) + ramp(distance - radius.x) - ramp(distance - radius.y));
        return float4(coverage, height, gradient * (left_wall - right_wall), gradient * gradient * (left_wall + right_wall));
    }

    auto joint(const Material_field field, const Surface_location at, const float depth, const uint axis) const -> float4 {
        const float pitch = record.panel[axis];
        const float width = metal::min(record.joint_width, 0.49F * pitch);
        const float d = record.joint_depth;
        const float2 steps(at.dx[axis], at.dy[axis]);
        const float line = metal::floor(at.point[axis] / pitch + 0.5F);
        const float distance = at.point[axis] - pitch * line;
        const auto evaluated = [&] {
            const uint along = 1U - axis;
            const float scale = metal::max(12.0F * width, 0.045F * record.panel[along]);
            const Surface_location edge{float3(at.point[along] / scale, line, 0.0F), float3(at.dx[along] / scale, 0.0F, 0.0F), float3(at.dy[along] / scale, 0.0F, 0.0F)};
            const float3 marks = filtered_fbm(edge, {2.0F, 0.48F, 2.1F}, branch(field.finish.seed, 13U + axis));
            const float extent = metal::min(0.49F * pitch, width * (1.0F + 0.36F * marks.x));
            const float bottom = extent * metal::select(0.14F, 0.26F, d > 0.0F);
            const float gradient = -d / (extent - bottom);
            const float open = metal::max(bottom, extent - metal::max(0.0F, safe_div(depth, -gradient)));
            const float2 radius(open, bottom);
            const float3 location = float3(distance, steps) - 0.31F * width * marks;
            const float4 sampled = reveal(location.x, location.yz, radius, gradient);
            const float4 average(2.0F * open / pitch, gradient * (open * open - bottom * bottom) / pitch, 0.0F, 2.0F * gradient * gradient * (open - bottom) / pitch);
            const float resolved = detail_weight((metal::abs(steps.x) + metal::abs(steps.y)) / pitch);
            return open > bottom ? metal::mix(average, sampled, resolved) : float4(0.0F);
        };
        const bool visible = d > 0.0F ? depth < d : depth <= 0.0F && d < 0.0F;
        return width > 0.0F && visible && metal::abs(distance) <= 1.6F * width + 0.5F * (metal::abs(steps.x) + metal::abs(steps.y)) ? evaluated() : float4(0.0F);
    }

    auto facing(const Material_field field, const Surface_location at, const metal::float2x2 board) const -> float4 {
        const bool cut_stock = record.saw_spacing > 0.0F && record.saw_depth != 0.0F;
        const auto evaluated = [&] {
            const float width = record.board_width;
            const float length = record.board_length > 0.0F ? record.board_length : 9.0F * width;
            const Surface_location site = chart(at, board, float2(1.0F));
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
            const float2 contact_scale = float2(1.0F, 1.8F) / bounded;
            const Surface_location contact_site{float3(point * contact_scale, 0.0F), float3(site.dx.xy * contact_scale, 0.0F), float3(site.dy.xy * contact_scale, 0.0F)};
            const uint id = branch(field.finish.seed, as_type<uint>(stock.w));
            const float3 contact = filtered_fbm(contact_site, {2.0F, 0.47F, 2.3F}, id);
            const float attached = metal::smoothstep(-0.39F, 0.29F, contact.x + 0.32F * (stock.x - 0.5F));
            const auto transfer = [&] {
                const float4 knot_mark = field.drawn(cell, 16U);
                const float2 stretch(4.2F / plank.z, 2.9F / width);
                const float2 knot = (point - float2((0.18F + 0.64F * knot_mark.x) * plank.z, knot_mark.y * width)) * stretch;
                const float twist = 0.102F * width * metal::exp2(-metal::length_squared(knot)) * float(knot_mark.w < 0.43F);
                const float warp = twist * knot.y + 0.062F * width * contact.x;
                const float2 gradient = twist * (float2(0.0F, stretch.y) - (2.0F * M_LN2_F * knot.y) * knot * stretch);
                const float2 slope = float2(metal::dot(gradient, site.dx.xy), metal::dot(gradient, site.dy.xy)) + 0.062F * width * contact.yz;
                const Surface_location wool{
                    float3((point + float2(0.0F, warp)) * grain_scale, 0.0F),
                    float3((site.dx.xy + float2(0.0F, slope.x)) * grain_scale, 0.0F),
                    float3((site.dy.xy + float2(0.0F, slope.y)) * grain_scale, 0.0F)
                };
                const float3 grain = filtered_fbm(wool, {2.0F, 0.48F, 2.44F}, branch(id, 3U));
                const float2 direction(1.0F, 0.37F + 0.58F * (stock.y - 0.5F));
                const auto saw = [&] {
                    const float spacing = record.saw_spacing * (0.92F + 0.18F * stock.x);
                    const float arc = 0.14F * point.y * point.y / width + 0.36F * record.saw_spacing * contact.x;
                    const float phase = (metal::dot(point, direction) + arc) / spacing;
                    const float2 bearing = direction + float2(0.0F, 0.28F * point.y / width);
                    const float2 steps = (float2(metal::dot(site.dx.xy, bearing), metal::dot(site.dy.xy, bearing)) + 0.36F * record.saw_spacing * contact.yz) / spacing;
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
                const float2 blend(footprint_half_plane(distance.x, xsteps), footprint_half_plane(distance.y, ysteps));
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
        const float2 nominal = metal::any(record.aggregate_sizes > 0.0F) ? record.aggregate_sizes : grain_pitch * float2(0.19F, 0.43F);
        const float2 sizes = metal::max(float2(0.0F), float2(metal::min(nominal.x, nominal.y), metal::max(nominal.x, nominal.y)));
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
            const Surface_location site = chart(at, metal::float2x2(1.0F), float2(1.0F / fracture_scale));
            const float3 chips = filtered_fbm(site, {3.0F, 0.57F, 2.22F}, branch(field.finish.seed, 19U));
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
        const auto aggregate_tone = [&](const uint grade, const float mark) { return metal::mix(metal::mix(dark, light, mark), record.base, 0.48F * float(grade != 0U)); };
        const auto aggregate_color = [&](const uint grade, const float4 mark, const float3 point, const float width, const float rind) {
            const float mineral = filtered_gradient(point * 5.0F + 11.0F * mark.xyz, 5.0F * width, branch(grades[grade].seed, 13U));
            return aggregate_tone(grade, mark.x) * float4(float3(1.0F + 0.23F * mineral - 0.11F * rind), 1.0F);
        };
        const auto aggregate_mean = [&](const uint grade) { return aggregate_tone(grade, 0.5F); };
        const auto stone = aggregate_section(grades, stock_at, float2(wash_clearance, fracture), record.aggregate_relief * (0.22F - 0.16F * lapped), aggregate_color, aggregate_mean);
        const float mineral = metal::saturate(stone.coverage.x + stone.coverage.y);
        const float pullout = metal::saturate(stone.coverage.z);
        const Moments pores = air(field, paste_at, board) * metal::saturate(1.0F - mineral - pullout);
        const float porosity = metal::saturate(pores.surface.x + pullout);
        const float binder = metal::saturate(1.0F - mineral - porosity);
        const Moments tie = ties(field, at, depth);
        const float4 joint_x = joint(field, at, depth, 0U);
        const float4 joint_y = joint(field, at, depth, 1U);
        const float4 seam = metal::select(joint_y, joint_x, metal::abs(joint_x.y) >= metal::abs(joint_y.y));
        const float joint_share = 1.0F - (1.0F - joint_x.x) * (1.0F - joint_y.x);
        const float solid_share = (1.0F - tie.surface.x) * (1.0F - joint_share);
        const float transfer = metal::max(metal::abs(record.board_relief), metal::max(metal::abs(record.board_lift), metal::abs(record.saw_depth)));
        const float transfer_depth = record.board_transfer_depth > 0.0F ? record.board_transfer_depth : transfer;
        const float retains = metal::exp2(-safe_div(paste_depth, transfer_depth, 18.0F * float(paste_depth > 0.0F))) * (1.0F - fracture);
        const float form_height = metal::select(lining.x, metal::min(0.0F, lining_cut), cut_face);
        const auto texture = [&](const float scale, const uint stream, const metal_octaves_parameters octaves) {
            return filtered_fbm({stock_at.point / scale, stock_at.dx / scale, stock_at.dy / scale}, octaves, branch(field.finish.seed, stream));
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
            return metal::saturate(source + 0.22F * tie.surface.x + 0.27F * joint_share) * retains;
        };
        const float stain = record.stain_strength > 0.0F ? deposition() : 0.0F;
        const float pigment_share = metal::saturate(stain * record.stain_strength);
        const float3 density = 1.0F + float3(1.07F, 1.0F, 0.92F) * contrast * (0.83F * matrix.x + 0.38F * paste.x) + contact_tone;
        const float4 paste_color = metal::mix(record.base * float4(metal::max(float3(0.0F), density), 1.0F), record.stain, pigment_share);
        const float4 stone_color = metal::mix(stone.pigment, mineral * record.stain, 0.23F * pigment_share);
        const float4 pore_color = pores.pigment + pullout * metal::mix(record.base, record.recess, 0.41F);
        const float4 face = binder * paste_color + stone_color + pore_color;
        const float seam_mix = 0.34F * metal::saturate(safe_div(metal::abs(seam.y), metal::abs(record.joint_depth)));
        const float4 color = solid_share * face + (1.0F - tie.surface.x) * (joint_share * paste_color + seam_mix * (record.recess - paste_color)) + tie.pigment;
        const float paste_relief = record.paste_relief * (1.0F - 0.78F * lapped + 0.34F * wash + 0.62F * fracture);
        const float paste_height = binder * (form_height + paste_relief * (paste.x + 0.23F * matrix.x));
        const float height = -removal_depth + solid_share * (paste_height + stone.height + pores.surface.y) + (1.0F - tie.surface.x) * seam.y + tie.surface.y;
        const float retained = detail_weight(stock_at.footprint() / paste_scale);
        const float micro_slope = paste_relief / paste_scale;
        const float micro = micro_slope * micro_slope * (1.0F - retained * retained) * binder;
        const float2 pore_slope = (metal::transpose(surface_axes(stock_at)) * float3(pores.slope, 0.0F)).xy;
        const float variance = metal::max(0.0F, stone.energy + pores.energy - metal::length_squared(stone.slope + pore_slope));
        const float edge_variance = metal::max(0.0F, seam.w - seam.z * seam.z + tie.energy - metal::length_squared(tie.slope));
        const float unresolved = solid_share * (variance + micro + retains * retains * lining.w) + edge_variance;
        const float paste_response = 0.26F * matrix.x + 0.17F * paste.x - 0.12F * contact_tone + 0.08F * pigment_share;
        const float paste_roughness = metal::saturate(field.finish.roughness * (1.0F - 0.30F * lapped) + 0.13F * fracture + 0.08F * wash + paste_response);
        const float mineral_roughness = metal::saturate(record.aggregate_roughness + 0.14F * fracture + 0.075F * wash);
        const float cavity_roughness = metal::min(1.0F, 0.73F + 0.19F * fracture);
        const float tie_roughness = metal::mix(0.78F, 0.61F, metal::saturate(record.tie_fill));
        const float4 rates(paste_roughness, mineral_roughness, cavity_roughness, tie_roughness);
        const float4 alpha = rates * rates;
        const float4 shares(solid_share * binder + (1.0F - tie.surface.x) * joint_share, solid_share * stone.coverage.x, solid_share * porosity, tie.surface.x);
        const float grit = metal::saturate(metal::mix(paste_roughness, mineral_roughness, 0.4F) + 0.08F * wash);
        const float grit_alpha = grit * grit;
        const float roughness = metal::sqrt(metal::sqrt(metal::dot(alpha * alpha, shares) + solid_share * stone.coverage.y * grit_alpha * grit_alpha + unresolved));
        const float facing_slope = safe_div(53.0F * metal::abs(record.board_relief), record.board_width) + safe_div(metal::abs(record.saw_depth), record.saw_spacing);
        const float imprint = (1.0F - lapped) * retains * solid_share * binder * lining.z * (1.0F - metal::exp2(-8.0F * metal::max(0.0F, facing_slope)));
        return field.built(color, height, roughness, float4(stain, porosity * solid_share, tie.surface.x, joint_share * (1.0F - tie.surface.x)), axial_moment(fiber), imprint);
    }
};

#endif
