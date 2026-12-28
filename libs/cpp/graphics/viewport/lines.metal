#include <metal_stdlib>

#include "bodies.h"
#include "graphics/scheduling/ordering.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/vector/chains.hpp"
#include "graphics/vector/paths.h"
#include "lines.h"
#include "measures.h"
#include "sections.h"
#include "view.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool notched [[function_constant(viewport_section_constant_notched)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Triangle {
    metal::float3x3 points;
    metal::float3x3 normals;

    [[gnu::always_inline]] static auto of(const device viewport_body& body, const viewport::Placement placement, const uint face) -> Triangle {
        const auto point = [&](const uint corner) { return placement.point(float3(body.positions[body.triangles[3U * face + corner]])); };
        const auto normal = [&](const uint corner) { return safe_normalize(placement.outward(viewport::corner_normal(body, 3U * face + corner))); };
        return {metal::float3x3(point(0U), point(1U), point(2U)), metal::float3x3(normal(0U), normal(1U), normal(2U))};
    }
};

struct Edge_side {
    float3 normal;
    float3 heading;
    float2 facing;
    viewport_identity identity;

    auto seen(const float share) const -> bool { return metal::mix(facing.x, facing.y, share) > 0.0F; }

    auto turns() const -> bool { return seen(0.0F) != seen(1.0F); }

    auto turning() const -> float { return facing.x / (facing.x - facing.y); }
};

struct Edge_parts {
    float2 breaks;
    uint2 ends;
    bool split;
};

struct Level_steps {
    int3 above;

    static auto of(constant viewport_level& level, const float3 values) -> Level_steps {
        const float3 risen = values - level.first;
        const float3 steps = metal::isinf(level.interval) ? metal::select(float3(-1.0F), float3(0.0F), risen >= 0.0F) : metal::floor(risen / level.interval);
        return {int3(metal::clamp(steps, -1.0F, float(metal::min(level.count, uint(viewport_most_steps))) - 1.0F))};
    }

    auto lowest() const -> int { return metal::min3(above.x, above.y, above.z); }

    auto count() const -> uint { return uint(metal::max3(above.x, above.y, above.z) - lowest()); }

    auto entry(const int step) const -> uint {
        const bool3 falling = above >= step && above.yzx < step;
        return falling.x ? 0U : falling.y ? 1U : 2U;
    }

    auto exit(const int step) const -> uint {
        const bool3 rising = above < step && above.yzx >= step;
        return rising.x ? 0U : rising.y ? 1U : 2U;
    }
};

struct Level_crossings {
    metal::float3x3 points;
    float3 values;
    float slack;
    uint3 sides;
    Level_steps steps;
    viewport_identity identity;
    uint body;
    uint face;
    uint pen;
    uint count;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto flagged(const viewport_line_flags kind, const bool held) -> uint { return held ? uint(kind) : 0U; }

static inline auto pen_of(constant viewport_pen* const pens, const uint count, const uint kinds) -> uint {
    struct Choice {
        uint rank;
        uint pen;
    };

    return fold(Steps<viewport_most_pens>(count), Choice{metal::ctz(0U), viewport_none}, [&](const uint index, const Choice held) {
        const uint rank = metal::ctz(uint(pens[index].kinds) & kinds);
        return rank < held.rank ? Choice{rank, index} : held;
    }).pen;
}

[[gnu::always_inline]] static inline auto toward_eye(const viewport::View view, const float3 point) -> float3 { return metal::mix(-view.forward, view.origin - point, view.spread); }

static inline auto left_by(constant viewport_section& section, const float3 start, const float3 end, const uint own) -> float4 {
    const float sense = notched ? 1.0F : -1.0F;
    const float2 shared = fold(Steps<viewport_section_most_planes>(section.count), float2(0.0F, 1.0F), [&](const uint index, const float2 held) {
        const viewport_plane plane = section.planes[index];
        const float2 inside = sense * (float2(viewport::beyond(plane, start), viewport::beyond(plane, end)) + section.tolerance);
        const float crossing = inside.x / (inside.x - inside.y);
        const float2 part(inside.x >= 0.0F ? 0.0F : inside.y > 0.0F ? crossing : 1.0F, inside.y >= 0.0F ? 1.0F : inside.x > 0.0F ? crossing : 0.0F);
        return index + 1U == own ? held : float2(metal::max(held.x, part.x), metal::min(held.y, part.y));
    });
    const float2 found = shared.x < shared.y ? shared : float2(0.0F);
    const float4 outside = shared.x < shared.y ? float4(0.0F, shared.x, shared.y, 1.0F) : float4(0.0F, 1.0F, 0.0F, 0.0F);
    return notched && own == 0U && section.count > 0U ? outside : float4(found, float2(0.0F));
}

// --- [EDGES]

[[gnu::always_inline]] static inline auto edge_side(
    const device viewport_body& body, const viewport::Placement placement, const viewport::View view, const uint3 sides, const uint edge, const uint face, const float3 start) -> Edge_side {
    const Triangle triangle = Triangle::of(body, placement, face);
    const uint corner = sides.x == edge ? 0U : sides.y == edge ? 1U : 2U;
    const uint far = (corner + 1U) % 3U;
    const bool along = metal::all(triangle.points[corner] == start);
    const auto cosine = [&](const uint at) { return metal::dot(triangle.normals[at], safe_normalize(toward_eye(view, triangle.points[at]))); };
    const float3 heading = triangle.points[far] - triangle.points[corner];
    return {
        safe_normalize(triangle.normals[corner] + triangle.normals[far]),
        placement.mirrored ? -heading : heading,
        float2(cosine(along ? corner : far), cosine(along ? far : corner)),
        viewport::identity_of(body, face)
    };
}

static inline auto edge_parts(const thread Edge_side& first, const thread Edge_side& second, const viewport_edge edge) -> Edge_parts {
    const float2 turning(first.turns() ? first.turning() : 0.0F, second.turns() ? second.turning() : 0.0F);
    const bool alike = first.turns() && second.turns() && metal::abs(turning.x - turning.y) <= 0x1p-10F;
    const bool ordered = turning.x <= turning.y;
    const uint2 faces = uint2(edge.faces[0], edge.faces[1]) | uint(viewport_turning);
    return {ordered ? turning : turning.yx, ordered ? faces : faces.yx, !alike && (first.turns() || second.turns())};
}

template <typename Visit>
[[gnu::always_inline]] static inline auto each_edge_line(const device viewport_body* const bodies,
    const device viewport_topology* const topologies,
    constant viewport_section& section,
    constant viewport_lines& lines,
    constant viewport_pen* const pens,
    const uint index,
    const Visit visit) -> uint {
    const uint number = partition_point(0U, lines.bodies, [&](const uint at) { return topologies[at].first_edge <= index; }) - 1U;
    const device viewport_body& body = bodies[number];
    const device viewport_topology& topology = topologies[number];
    const uint place = index - topology.first_edge;
    const viewport_edge edge = topology.edges[place];
    const viewport::Placement placement = viewport::Placement::of(body);
    const float3 start = placement.point(float3(body.positions[edge.ends[0]]));
    const float3 end = placement.point(float3(body.positions[edge.ends[1]]));
    const uint marked = flagged(viewport_line_flags_mark, topology.marks != nullptr && topology.marks[place] != 0U);
    const auto line = [&](const float2 shares, const uint2 ends, const uint kinds, const uint pen, const float turn, const viewport_identity identity) -> viewport_segment {
        const float3 from = metal::mix(start, end, shares.x);
        const float3 to = metal::mix(start, end, shares.y);
        const float4 kept = left_by(section, from, to, 0U);
        const bool drawn = shares.x < shares.y && metal::any(kept.xz < kept.yw) && metal::any(from != to);
        return {
            from,
            to,
            kept,
            turn,
            0.0F,
            viewport_line_flags(kinds),
            drawn ? pen : uint(viewport_none),
            identity.object,
            identity.material,
            number,
            place,
            viewport_none,
            0U,
            viewport_none,
            {ends.x, ends.y}
        };
    };
    const uint2 whole(edge.ends[0], edge.ends[1]);
    const auto open = [&] {
        const uint face = metal::min(edge.faces[0], edge.faces[1]);
        const uint kinds = uint(viewport_line_flags_boundary) | marked;
        const viewport_segment made = line(
            float2(0.0F, 1.0F), whole, kinds, pen_of(pens, lines.pens, kinds), 0.0F, face != viewport_none ? viewport::identity_of(body, face) : viewport_identity{body.object, body.material, 0U});
        const bool drawn = made.pen != viewport_none;
        drawn ? void(visit(0U, made)) : void();
        return uint(drawn);
    };
    const auto folded = [&] {
        const viewport::View view = viewport::View::from(section.camera);
        const auto side = [&](const uint face) { return edge_side(body, placement, view, uint3(topology.sides[face]), place, face, start); };
        const Edge_side first = side(edge.faces[0]);
        const Edge_side second = side(edge.faces[1]);
        const float angle = viewport::angle_between(first.normal, second.normal);
        const float turn = metal::copysign(angle, metal::dot(metal::cross(first.normal, second.normal), first.heading));
        const uint plain = marked
                           | flagged(viewport_line_flags_object, first.identity.object != second.identity.object)
                           | flagged(viewport_line_flags_material, first.identity.material != second.identity.material)
                           | flagged(viewport_line_flags_crease, angle > lines.crease);
        const uint turned = plain | uint(viewport_line_flags_contour);
        const uint2 choices(pen_of(pens, lines.pens, plain), pen_of(pens, lines.pens, turned));
        const Edge_parts parts = edge_parts(first, second, edge);
        const bool split = parts.split && choices.x != choices.y;
        const float4 places(0.0F, split ? parts.breaks : float2(0.0F), 1.0F);
        const uint4 marks(whole.x, split ? parts.ends : uint2(whole.x), whole.y);
        return fold(Steps<3U>(), 0U, [&](const uint part, const uint rank) {
            const float2 shares(places[part], places[part + 1U]);
            const uint from = shares.x == 0.0F ? whole.x : marks[part];
            const float middle = 0.5F * (shares.x + shares.y);
            const bool outline = split ? first.seen(middle) != second.seen(middle) : parts.split || (first.seen(0.0F) != second.seen(0.0F) && !first.turns());
            const viewport_segment made = line(
                shares, uint2(from, marks[part + 1U]), outline ? turned : plain, outline ? choices.y : choices.x, turn, second.seen(middle) && !first.seen(middle) ? second.identity : first.identity);
            const bool drawn = made.pen != viewport_none;
            drawn ? void(visit(rank, made)) : void();
            return rank + uint(drawn);
        });
    };
    return edge.faces[0] != viewport_none && edge.faces[1] != viewport_none ? folded() : open();
}

// --- [LEVELS]

[[gnu::always_inline]] static inline auto level_values(constant viewport_level& level, constant viewport_section& section, const Triangle triangle, const float3 attributes) -> float3 {
    const auto each_corner = [&](const auto value) { return float3(value(0U), value(1U), value(2U)); };
    const viewport::View view = viewport::View::from(section.camera);
    const viewport_plane plane = level.cut > 0U ? section.planes[level.cut - 1U] : level.plane;
    const float4 light(level.light);
    switch (level.field) {
    case viewport_field_distance:
        return each_corner([&](const uint corner) { return viewport::beyond(plane, triangle.points[corner]); }) + (level.cut > 0U ? section.tolerance : 0.0F);
    case viewport_field_facing:
        return each_corner([&](const uint corner) { return metal::dot(triangle.normals[corner], safe_normalize(toward_eye(view, triangle.points[corner]))); });
    case viewport_field_light:
        return each_corner([&](const uint corner) { return metal::dot(triangle.normals[corner], safe_normalize(light.xyz - light.w * triangle.points[corner])); });
    case viewport_field_attribute:
        return attributes;
    }
}

[[gnu::always_inline]] static inline auto level_crossings(const device viewport_body* const bodies,
    const device viewport_topology* const topologies,
    constant viewport_section& section,
    constant viewport_lines& lines,
    constant viewport_pen* const pens,
    constant viewport_level& level,
    const uint index) -> Level_crossings {
    const uint number = partition_point(0U, lines.bodies, [&](const uint at) { return topologies[at].first_triangle <= index; }) - 1U;
    const device viewport_body& body = bodies[number];
    const device viewport_topology& topology = topologies[number];
    const uint face = index - topology.first_triangle;
    const Triangle triangle = Triangle::of(body, viewport::Placement::of(body), face);
    const auto carried = [&](const uint corner) { return topology.attributes[body.triangles[3U * face + corner]]; };
    const float3 values = level_values(level, section, triangle, topology.attributes != nullptr ? float3(carried(0U), carried(1U), carried(2U)) : float3(NAN));
    const Level_steps steps = Level_steps::of(level, values);
    const uint pen = pen_of(pens, lines.pens, uint(level.kind));
    const viewport_identity identity = level.cut > 0U ? viewport_identity{body.object, body.cut_material, level.cut} : viewport::identity_of(body, face);
    const auto spanned = [&] {
        const float3 depths = viewport::View::from(section.camera).forward * triangle.points;
        return metal::max3(depths.x, depths.y, depths.z) - metal::min3(depths.x, depths.y, depths.z);
    };
    return {
        triangle.points,
        values,
        level.field == viewport_field_facing ? spanned() : 0.0F,
        uint3(topology.sides[face]),
        steps,
        identity,
        number,
        face,
        pen,
        pen != viewport_none && present(values) ? steps.count() : 0U
    };
}

[[gnu::always_inline]] static inline auto level_line(const Level_crossings found, constant viewport_section& section, constant viewport_level& level, const uint row, const uint rank)
    -> viewport_segment {
    const int step = found.steps.lowest() + 1 + int(rank);
    const float value = step == 0 ? level.first : metal::fma(float(step), level.interval, level.first);
    const auto crossing = [&](const uint low, const uint high) {
        return metal::mix(found.points[low], found.points[high], metal::saturate((value - found.values[low]) / (found.values[high] - found.values[low])));
    };
    const uint entry = found.steps.entry(step);
    const uint exit = found.steps.exit(step);
    const float3 start = crossing((entry + 1U) % 3U, entry);
    const float3 end = crossing(exit, (exit + 1U) % 3U);
    return {
        start,
        end,
        left_by(section, start, end, level.cut),
        0.0F,
        found.slack,
        level.kind,
        found.pen,
        found.identity.object,
        found.identity.material,
        found.body,
        found.face,
        row,
        uint(step),
        viewport_none,
        {found.sides[entry], found.sides[exit]}
    };
}

// --- [CHAINS]

static inline auto turned(const viewport_segment held, const bool backward) -> viewport_segment {
    viewport_segment made = held;
    made.start = backward ? held.end : held.start;
    made.end = backward ? held.start : held.end;
    made.kept = backward ? packed_float4(1.0F - float4(held.kept).wzyx) : held.kept;
    made.ends[0] = held.ends[backward ? 1U : 0U];
    made.ends[1] = held.ends[backward ? 0U : 1U];
    return made;
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [COUNTS]

[[kernel]] void viewport_edge_counts(device uint* const counts [[buffer(0)]],
    const device viewport_body* const bodies [[buffer(1)]],
    const device viewport_topology* const topologies [[buffer(2)]],
    constant viewport_section& section [[buffer(3)]],
    constant viewport_lines& lines [[buffer(4)]],
    constant viewport_pen* const pens [[buffer(5)]]) {
    const uint index = grid_index().x;
    counts[index] = each_edge_line(bodies, topologies, section, lines, pens, index, [](const uint, const viewport_segment) {});
}

[[kernel]] void viewport_level_counts(device uint* const counts [[buffer(0)]],
    const device viewport_body* const bodies [[buffer(1)]],
    const device viewport_topology* const topologies [[buffer(2)]],
    constant viewport_section& section [[buffer(3)]],
    constant viewport_lines& lines [[buffer(4)]],
    constant viewport_pen* const pens [[buffer(5)]],
    constant viewport_level* const levels [[buffer(6)]]) {
    const uint2 index = grid_position();
    counts[lines.edges + index.y * lines.triangles + index.x] = level_crossings(bodies, topologies, section, lines, pens, levels[index.y], index.x).count;
}

[[kernel]] void viewport_line_room(
    device uint& used [[buffer(0)]], const device uint* const sums [[buffer(1)]], constant uint& count [[buffer(2)]], constant uint& room [[buffer(3)]], constant uint& parts [[buffer(4)]]) {
    const uint needed = sums[count] / parts;
    used = needed <= room ? needed : 0U;
}

// --- [SEGMENTS]

[[kernel]] void viewport_edge_lines(device viewport_segment* const segments [[buffer(0)]],
    const device uint* const starts [[buffer(1)]],
    const device uint& used [[buffer(2)]],
    const device viewport_body* const bodies [[buffer(3)]],
    const device viewport_topology* const topologies [[buffer(4)]],
    constant viewport_section& section [[buffer(5)]],
    constant viewport_lines& lines [[buffer(6)]],
    constant viewport_pen* const pens [[buffer(7)]]) {
    const uint index = grid_index().x;
    const uint row = starts[index];
    const auto written = [&] { each_edge_line(bodies, topologies, section, lines, pens, index, [&](const uint rank, const viewport_segment made) { segments[row + rank] = made; }); };
    used > 0U && starts[index + 1U] > row ? written() : void();
}

[[kernel]] void viewport_level_lines(device viewport_segment* const segments [[buffer(0)]],
    const device uint* const starts [[buffer(1)]],
    const device uint& used [[buffer(2)]],
    const device viewport_body* const bodies [[buffer(3)]],
    const device viewport_topology* const topologies [[buffer(4)]],
    constant viewport_section& section [[buffer(5)]],
    constant viewport_lines& lines [[buffer(6)]],
    constant viewport_pen* const pens [[buffer(7)]],
    constant viewport_level* const levels [[buffer(8)]]) {
    const uint2 index = grid_position();
    const device uint* const row = starts + lines.edges + index.y * lines.triangles + index.x;
    const uint first = row[0];
    const uint count = used > 0U ? row[1] - first : 0U;
    const auto written = [&] {
        const Level_crossings found = level_crossings(bodies, topologies, section, lines, pens, levels[index.y], index.x);
        each(Steps<viewport_most_steps>(count), [&](const uint rank) { segments[first + rank] = level_line(found, section, levels[index.y], index.y, rank); });
    };
    count > 0U ? written() : void();
}

// --- [CHAINS]

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_joints(device viewport_junction* const junctions [[buffer(0)]],
    const device viewport_segment* const segments [[buffer(1)]],
    const device viewport_topology* const topologies [[buffer(2)]],
    constant uint& count [[buffer(3)]],
    constant viewport_lines& lines [[buffer(4)]],
    const uint number [[thread_position_in_grid]]) {
    const auto joined = [&] {
        const device viewport_segment& segment = segments[number];
        const uint first = segment.pen * lines.vertices + topologies[segment.body].first_vertex;
        each(Steps<2U>(segment.level == viewport_none ? 2U : 0U), [&](const uint end) {
            const uint at = segment.ends[end];
            const auto met = [&] {
                device viewport_junction& junction = junctions[first + at];
                metal::atomic_fetch_add_explicit(&junction.lines, 1U, metal::memory_order_relaxed);
                metal::atomic_fetch_add_explicit(&junction.total, number, metal::memory_order_relaxed);
            };
            (at & viewport_turning) == 0U ? met() : void();
        });
    };
    number < count ? joined() : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_links(device vector_link* const links [[buffer(0)]],
    const device viewport_segment* const segments [[buffer(1)]],
    const device viewport_junction* const junctions [[buffer(2)]],
    const device uint* const starts [[buffer(3)]],
    const device viewport_body* const bodies [[buffer(4)]],
    const device viewport_topology* const topologies [[buffer(5)]],
    constant uint& count [[buffer(6)]],
    constant viewport_lines& lines [[buffer(7)]],
    const uint number [[thread_position_in_grid]]) {
    const auto linked = [&] {
        const viewport_segment segment = segments[number];
        const device viewport_topology& topology = topologies[segment.body];
        const auto entered = [&](const uint other, const uint at) { return 2U * other + uint(segments[other].ends[0] != at); };
        const auto across_vertex = [&](const uint at) {
            const device viewport_junction& junction = junctions[segment.pen * lines.vertices + topology.first_vertex + at];
            const uint other = metal::atomic_load_explicit(&junction.total, metal::memory_order_relaxed) - number;
            return metal::atomic_load_explicit(&junction.lines, metal::memory_order_relaxed) == 2U ? entered(other, at) : uint(vector_none);
        };
        const auto length_of = [&](const uint at) {
            const device viewport_body& body = bodies[segment.body];
            const viewport::Placement placement = viewport::Placement::of(body);
            const viewport_edge edge = topology.edges[at];
            return metal::distance(placement.point(float3(body.positions[edge.ends[0]])), placement.point(float3(body.positions[edge.ends[1]])));
        };
        const auto touching = [&](const uint other, const uint mark, const uint edge, const float3 point) {
            const device viewport_segment& held = segments[other];
            const uint way = 2U * other + uint(held.ends[0] != mark);
            const bool ends = held.pen == segment.pen && held.ends[way % 2U] == mark;
            const auto near = [&] { return metal::distance(float3(way % 2U == 0U ? held.start : held.end), point) <= 0x1p-10F * length_of(edge); };
            return ends && near() ? way : uint(vector_none);
        };
        const auto any_of = [&](const uint first, const uint last, const uint mark, const uint edge, const float3 point) {
            return fold(
                Steps<viewport_most_steps>(last - first),
                uint(vector_none),
                [&](const uint rank, const uint) { return touching(first + rank, mark, edge, point); },
                [](const uint way) { return way == vector_none; });
        };
        const auto level_row = [&](const uint level, const uint face) { return starts + lines.edges + level * lines.triangles + topology.first_triangle + face; };
        const auto across_edge = [&](const uint at, const float3 point) {
            const viewport_edge edge = topology.edges[at];
            const uint beside = edge.faces[0] == segment.place ? edge.faces[1] : edge.faces[1] == segment.place ? edge.faces[0] : uint(viewport_none);
            const auto met = [&] {
                const device uint* const row = level_row(segment.level, beside);
                const uint rank = row[1] > row[0] ? segment.step - segments[row[0]].step : uint(viewport_none);
                return rank < row[1] - row[0] ? touching(row[0] + rank, at, at, point) : uint(vector_none);
            };
            const uint smooth = beside != viewport_none ? met() : uint(vector_none);
            const device uint* const parts = starts + topology.first_edge + at;
            return smooth != vector_none ? smooth : any_of(parts[0], parts[1], viewport_turning | segment.place, at, point);
        };
        const auto across_face = [&](const uint face, const float3 point) {
            return fold(
                Steps<viewport_most_levels>(lines.levels),
                uint(vector_none),
                [&](const uint level, const uint) {
                    const device uint* const row = level_row(level, face);
                    return any_of(row[0], row[1], segment.place, segment.place, point);
                },
                [](const uint way) { return way == vector_none; });
        };
        const auto onward = [&](const uint at, const float3 point) {
            return segment.level != viewport_none ? across_edge(at, point) : (at & viewport_turning) != 0U ? across_face(at & ~uint(viewport_turning), point) : across_vertex(at);
        };
        const uint back = onward(segment.ends[0], float3(segment.start));
        links[number] = {back == vector_none ? back : back ^ 1U, onward(segment.ends[1], float3(segment.end))};
    };
    number < count ? linked() : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_order(device viewport_segment* const ordered [[buffer(0)]],
    device vector_contour* const chains [[buffer(1)]],
    const device viewport_segment* const segments [[buffer(2)]],
    const device vector_chain_place* const places [[buffer(3)]],
    const device vector_contour* const contours [[buffer(4)]],
    constant uint& count [[buffer(5)]],
    const uint number [[thread_position_in_grid]]) {
    const auto placed = [&] {
        const vector_chain_place found = places[number];
        const uint row = found.place / 2U;
        viewport_segment segment = turned(segments[number], found.place % 2U != 0U);
        segment.chain = found.contour;
        ordered[row] = segment;
        contours[found.contour].first_curve == row ? void(chains[found.contour] = contours[found.contour]) : void();
    };
    number < count ? placed() : void();
}
