#include <metal_stdlib>

#include "graphics/scheduling/ordering.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/vector/chains.hpp"
#include "graphics/vector/paths.h"
#include "graphics/vector/ribbons.h"
#include "lines.h"
#include "measures.h"
#include "model.h"
#include "view.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint most_steadied = 16U;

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

struct Drawn_part {
    float2 from;
    float2 to;
    float2 shares;
    float2 weights;
    uint count;

    [[gnu::always_inline]] static auto of(const viewport::View view, const device viewport_segment& segment, constant viewport_lines& lines) -> Drawn_part {
        const float3 start(segment.start);
        const float3 end(segment.end);
        const float3 first = (view.projection * float4(start, 1.0F)).xyw;
        const float3 last = (view.projection * float4(end, 1.0F)).xyw;
        const float2 wide = 1.0F + 2.0F * lines.margin / view.extent;
        const float2 aside = 2.0F * lines.reach / (view.extent * float2(metal::length(view.screen[0]), metal::length(view.screen[1])));
        const auto inside = [&](const float3 at) { return float4(at.z * wide + aside - at.xy, at.z * wide + aside + at.xy); };
        const float4 heads = inside(first);
        const float4 tails = inside(last);
        const float2 depths(view.distance(start) - view.near, view.distance(end) - view.near);
        const float4 crossings = heads / (heads - tails);
        const float4 enters = metal::select(float4(0.0F), crossings, heads < 0.0F);
        const float4 leaves = metal::select(float4(1.0F), crossings, tails < 0.0F);
        const float nearing = depths.x / (depths.x - depths.y);
        const float entry = metal::max(metal::max(enters.x, enters.y), metal::max3(enters.z, enters.w, depths.x < 0.0F ? nearing : 0.0F));
        const float exit = metal::min(metal::min(leaves.x, leaves.y), metal::min3(leaves.z, leaves.w, depths.y < 0.0F ? nearing : 1.0F));
        const bool seen = metal::all(metal::max(heads, tails) >= 0.0F) && metal::max(depths.x, depths.y) >= 0.0F && entry < exit;
        const auto clipped = [&]() -> Drawn_part {
            const auto pixel = [&](const float share) {
                const float3 at = metal::mix(first, last, share);
                return shading::ndc_to_pixel(at.xy / at.z, view.extent);
            };
            const float2 from = pixel(entry);
            const float2 to = pixel(exit);
            const float wanted = metal::clamp(metal::ceil(metal::distance(from, to) / lines.spacing), 1.0F, float(viewport_most_samples));
            return {from, to, float2(entry, exit), metal::mix(float2(first.z), float2(last.z), float2(entry, exit)), uint(wanted)};
        };
        return seen ? clipped() : Drawn_part{float2(0.0F), float2(0.0F), float2(0.0F), float2(1.0F), 1U};
    }

    auto seen() const -> bool { return shares.x < shares.y; }

    auto share(const uint place, const float within = 0.0F) const -> float {
        const float across = (float(place) + within) / float(count);
        const float weight = across * weights.x;
        return metal::mix(shares.x, shares.y, weight / (weights.y * (1.0F - across) + weight));
    }
};

struct Joint_places {
    uint stations;
    uint pieces;

    static auto of(const uint samples, const uint stations) -> Joint_places { return {stations, stations > 0U ? (samples + stations - 1U) / stations : 1U}; }

    auto piece_of(const uint place) const -> uint { return stations > 0U ? metal::min(place / stations, pieces - 1U) : 0U; }

    auto share(const thread Drawn_part& part, const uint joint) const -> float { return joint == 0U ? 0.0F : joint >= pieces ? 1.0F : part.share(joint * stations); }
};

struct Path_samples {
    uint first;
    uint count;
    bool closed;

    static auto of(const vector_contour chain, const device uint* const starts) -> Path_samples {
        const uint first = starts[chain.first_curve];
        return {first, starts[chain.first_curve + chain.curve_count] - first, chain.closed != 0U};
    }

    auto holds(const int place) const -> bool { return closed || (place >= 0 && place < int(count)); }

    auto at(const int place) const -> uint { return first + (closed ? uint(place + int(most_steadied * count)) % count : uint(metal::clamp(place, 0, int(count) - 1))); }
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
    const viewport_identity own = viewport::identity_of(body, face);
    const viewport_identity identity = level.cut > 0U ? viewport_identity{own.object, body.cut_material != viewport_none ? body.cut_material : own.material, level.cut} : own;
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
    const uint2 ends(found.sides[entry], found.sides[exit]);
    return {
        start,
        end,
        ends.x == ends.y ? float4(0.0F) : left_by(section, start, end, level.cut),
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
        {ends.x, ends.y}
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

// --- [RUNS]

static inline auto row_holding(const device uint* const starts, const uint rows, const uint index) -> uint {
    return partition_point(0U, rows, [&](const uint row) { return starts[row + 1U] <= index; });
}

static inline auto stroke_of(const viewport_pen pen, const viewport_line_state state) -> viewport_pen_stroke {
    switch (state) {
    case viewport_line_state_gone:
        return {viewport_none, viewport_none, viewport_none, 0U, 0U};
    case viewport_line_state_shown:
        return pen.visible;
    case viewport_line_state_hidden:
        return pen.hidden;
    case viewport_line_state_within:
        return pen.within;
    }
}

static inline auto cut_state(const uint2 names, const viewport_identity left, const viewport_identity under, const viewport_identity right) -> viewport_line_state {
    const auto shows = [&](const uint name) { return name == left.object || name == under.object || name == right.object; };
    const uint object = shows(names.x) ? names.x : names.y;
    const bool touching = left.cut != 0U && right.cut != 0U && left.object != right.object;
    const bool alone = left.cut == 0U && right.cut == 0U;
    const bool drawn = touching ? object == metal::min(left.object, right.object) : alone || shows(object);
    return !drawn ? viewport_line_state_gone : touching && left.material == right.material ? viewport_line_state_within : viewport_line_state_shown;
}

static inline auto station_values(const float distance, const viewport_line_sample sample, const float turn) -> packed_float4 {
    return packed_float4(distance, metal::max(sample.behind, 0.0F), metal::max(-sample.behind, 0.0F), turn);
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

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_links(device Chain_link* const links [[buffer(0)]],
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
    const device Chain_place* const places [[buffer(3)]],
    const device vector_contour* const contours [[buffer(4)]],
    constant uint& count [[buffer(5)]],
    const uint number [[thread_position_in_grid]]) {
    const auto placed = [&] {
        const Chain_place found = places[number];
        const uint row = found.place / 2U;
        viewport_segment segment = turned(segments[number], found.place % 2U != 0U);
        segment.chain = found.contour;
        ordered[row] = segment;
        contours[found.contour].first_curve == row ? void(chains[found.contour] = contours[found.contour]) : void();
    };
    number < count ? placed() : void();
}

// --- [SAMPLES]

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_sample_counts(device uint* const counts [[buffer(0)]],
    const device viewport_segment* const segments [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    constant viewport_section& section [[buffer(3)]],
    constant viewport_lines& lines [[buffer(4)]],
    const uint row [[thread_position_in_grid]]) {
    row < count ? void(counts[row] = Drawn_part::of(viewport::View::from(section.camera), segments[row], lines).count) : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_samples(device viewport_line_sample* const samples [[buffer(0)]],
    const device viewport_segment* const segments [[buffer(1)]],
    const device uint* const starts [[buffer(2)]],
    constant uint& rows [[buffer(3)]],
    const device viewport_body* const bodies [[buffer(4)]],
    constant uint& count [[buffer(5)]],
    constant viewport_section& section [[buffer(6)]],
    constant viewport_lines& lines [[buffer(7)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(0)]],
    const metal::texture2d<uint, metal::access::read> identities [[texture(1)]],
    const metal::texture2d<float, metal::access::read> depths [[texture(2)]],
    const uint index [[thread_position_in_grid]]) {
    const auto taken = [&] {
        constexpr float farthest = 0x1p20F;
        const uint row = row_holding(starts, rows, index);
        const device viewport_segment& segment = segments[row];
        const viewport::View view = viewport::View::from(section.camera);
        const bool bare = metal::is_null_texture(positions) && metal::is_null_texture(depths);
        const Drawn_part part = Drawn_part::of(view, segment, lines);
        const uint place = index - starts[row];
        const float share = part.share(place, 0.5F);
        const float distance = view.distance(metal::mix(float3(segment.start), float3(segment.end), share));
        const float2 along = safe_normalize(part.to - part.from);
        const float2 across = metal::any(along != 0.0F) ? float2(-along.y, along.x) : float2(1.0F, 0.0F);
        const float2 middle = metal::mix(part.from, part.to, (float(place) + 0.5F) / float(part.count));
        const auto beside = [&](const float side) { return uint2(metal::clamp(metal::floor(middle + side * across), float2(0.0F), view.extent - 1.0F)); };
        const auto reached = [&] {
            const auto place = viewport::Surfaces{positions, {}, identities, depths, section.camera.depth}.placed(view);
            return metal::max(view.distance(place(int2(beside(-1.0F)))), view.distance(place(int2(beside(1.0F)))));
        };
        const auto named = [&](const float side) { return viewport_identity_unpacked(identities.read(beside(side)).xy); };
        const float behind = metal::min((bare ? INFINITY : reached()) - distance, farthest);
        const float4 kept(segment.kept);
        const bool left = part.seen() && ((share >= kept.x && share < kept.y) || (share >= kept.z && share < kept.w));
        const bool bounds = segment.kinds == viewport_line_flags_cut && !metal::is_null_texture(identities);
        const viewport_line_state seen = bounds ? cut_state(uint2(segment.object, bodies[segment.body].object), named(-1.0F), named(0.0F), named(1.0F)) : viewport_line_state_shown;
        const bool hidden = behind < -(lines.bias * distance + segment.slack);
        const viewport_line_state state = !left ? viewport_line_state_gone : hidden ? viewport_line_state_hidden : seen;
        samples[index] = {distance, behind, state, uint(place == 0U && part.shares.x > 0.0F)};
    };
    index < count ? taken() : void();
}

// --- [JOINTS]

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_joint_counts(device uint* const counts [[buffer(0)]],
    const device viewport_segment* const segments [[buffer(1)]],
    const device uint* const starts [[buffer(2)]],
    const device vector_contour* const chains [[buffer(3)]],
    constant uint& sampled [[buffer(4)]],
    constant uint& count [[buffer(5)]],
    constant viewport_lines& lines [[buffer(6)]],
    const uint row [[thread_position_in_grid]]) {
    const auto counted = [&] {
        const vector_contour chain = chains[segments[row].chain];
        const bool ends = chain.closed == 0U && row + 1U == chain.first_curve + chain.curve_count;
        counts[row] = sampled > 0U ? Joint_places::of(starts[row + 1U] - starts[row], lines.stations).pieces + uint(ends) : 0U;
    };
    row < count ? counted() : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_joint_rows(device vector_joint* const joints [[buffer(0)]],
    const device viewport_segment* const segments [[buffer(1)]],
    const device uint* const starts [[buffer(2)]],
    const device uint* const firsts [[buffer(3)]],
    const device viewport_line_sample* const samples [[buffer(4)]],
    constant uint& rows [[buffer(5)]],
    constant uint& count [[buffer(6)]],
    constant viewport_section& section [[buffer(7)]],
    constant viewport_lines& lines [[buffer(8)]],
    const uint index [[thread_position_in_grid]]) {
    const auto placed = [&] {
        const uint row = row_holding(firsts, rows, index);
        const uint joint = index - firsts[row];
        const device viewport_segment& segment = segments[row];
        const viewport::View view = viewport::View::from(section.camera);
        const Drawn_part part = Drawn_part::of(view, segment, lines);
        const Joint_places places = Joint_places::of(part.count, lines.stations);
        const float3 point = metal::mix(float3(segment.start), float3(segment.end), places.share(part, joint));
        const uint nearest = joint >= places.pieces ? part.count - 1U : metal::min(joint * lines.stations, part.count - 1U);
        joints[index] = {point, 1.0F, station_values(view.distance(point), samples[starts[row] + nearest], segment.turn)};
    };
    index < count ? placed() : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_paths(device vector_ribbon_path* const paths [[buffer(0)]],
    const device vector_contour* const chains [[buffer(1)]],
    const device uint* const firsts [[buffer(2)]],
    constant uint& count [[buffer(3)]],
    const uint row [[thread_position_in_grid]]) {
    const auto stated = [&] {
        const vector_contour chain = chains[row];
        const uint first = firsts[chain.first_curve];
        paths[row] = {first, firsts[chain.first_curve + chain.curve_count] - first, chain.closed};
    };
    row < count ? stated() : void();
}

// --- [RUNS]

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_states(device uint* const states [[buffer(0)]],
    device uint* const events [[buffer(1)]],
    device metal::atomic_uint* const parted [[buffer(2)]],
    const device viewport_line_sample* const samples [[buffer(3)]],
    const device viewport_segment* const segments [[buffer(4)]],
    const device uint* const starts [[buffer(5)]],
    const device vector_contour* const chains [[buffer(6)]],
    constant uint& rows [[buffer(7)]],
    constant uint& joined [[buffer(8)]],
    constant uint& count [[buffer(9)]],
    constant viewport_lines& lines [[buffer(10)]],
    constant viewport_pen* const pens [[buffer(11)]],
    const uint index [[thread_position_in_grid]]) {
    const auto read = [&] {
        const device viewport_segment& segment = segments[row_holding(starts, rows, index)];
        const viewport_pen pen = pens[segment.pen];
        const Path_samples path = Path_samples::of(chains[segment.chain], starts);
        const int place = int(index - path.first);
        const auto state = [&](const int at) {
            const viewport_line_state own = samples[path.at(at)].state;
            const auto steadied = [&] {
                const int reach = int(metal::min(lines.steadied, most_steadied));
                const uint3 choices(viewport_line_state_shown, viewport_line_state_hidden, viewport_line_state_within);
                const uint3 votes = fold(Steps<2U * most_steadied + 1U>(uint(2 * reach + 1)), uint3(0U), [&](const uint step, const uint3 held) {
                    return held + uint3(uint(samples[path.at(at + int(step) - reach)].state) == choices);
                });
                const uint most = metal::max3(votes.x, votes.y, votes.z);
                const uint voted = votes[uint(own) - 1U] == most ? uint(own) : choices[votes.x == most ? 0U : votes.y == most ? 1U : 2U];
                return stroke_of(pen, viewport_line_state(voted)).stroke != viewport_none ? voted : uint(viewport_line_state_gone);
            };
            return own != viewport_line_state_gone && path.holds(at) ? steadied() : uint(viewport_line_state_gone);
        };
        const auto entered = [&](const int at) { return samples[path.at(at)].entered != 0U; };
        const uint own = state(place);
        const bool starting = own != 0U && (own != state(place - 1) || entered(place));
        const bool ending = own != 0U && (own != state(place + 1) || entered(place + 1));
        states[index] = own;
        events[index] = joined > 0U ? uint(starting) + uint(ending) : 0U;
        starting || ending ? metal::atomic_store_explicit(&parted[segment.chain], 1U, metal::memory_order_relaxed) : void();
    };
    index < count ? read() : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_rounds(device uint* const events [[buffer(0)]],
    const device uint* const parted [[buffer(1)]],
    const device uint* const states [[buffer(2)]],
    const device uint* const starts [[buffer(3)]],
    const device vector_contour* const chains [[buffer(4)]],
    constant uint& joined [[buffer(5)]],
    constant uint& count [[buffer(6)]],
    const uint row [[thread_position_in_grid]]) {
    const auto rounded = [&] {
        const uint first = starts[chains[row].first_curve];
        parted[row] == 0U && states[first] != 0U ? void(events[first] = 2U) : void();
    };
    joined > 0U && row < count ? rounded() : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_ribbons(device vector_ribbon* const ribbons [[buffer(0)]],
    const device uint* const states [[buffer(1)]],
    const device uint* const events [[buffer(2)]],
    const device viewport_line_sample* const samples [[buffer(3)]],
    const device viewport_segment* const segments [[buffer(4)]],
    const device uint* const starts [[buffer(5)]],
    const device uint* const firsts [[buffer(6)]],
    const device vector_contour* const chains [[buffer(7)]],
    constant uint& rows [[buffer(8)]],
    constant uint& drawn [[buffer(9)]],
    constant uint& count [[buffer(10)]],
    constant viewport_section& section [[buffer(11)]],
    constant viewport_lines& lines [[buffer(12)]],
    constant viewport_pen* const pens [[buffer(13)]],
    const uint index [[thread_position_in_grid]]) {
    const uint before = events[index];
    const auto written = [&] {
        const uint row = row_holding(starts, rows, index);
        const device viewport_segment& segment = segments[row];
        const vector_contour chain = chains[segment.chain];
        const Path_samples path = Path_samples::of(chain, starts);
        const uint first_joint = firsts[chain.first_curve];
        const uint place = index - path.first;
        const uint first = events[path.first];
        const uint total = events[path.first + path.count] - first;
        const auto parts = [&](const uint one, const uint next) { return states[one] != states[next] || samples[next].entered != 0U; };
        const auto anchored = [&](const bool ending) -> vector_ribbon_end {
            const viewport::View view = viewport::View::from(section.camera);
            const Drawn_part part = Drawn_part::of(view, segment, lines);
            const Joint_places places = Joint_places::of(part.count, lines.stations);
            const uint sample = index - starts[row];
            const uint piece = places.piece_of(sample);
            const float4 kept(segment.kept);
            const float2 stretch = part.share(sample, 0.5F) < kept.y ? kept.xy : kept.zw;
            const float at = ending ? stretch.y < part.share(sample, 1.5F) ? metal::min(stretch.y, sample + 1U == part.count ? part.shares.y : 1.0F) : part.share(sample + 1U)
                             : stretch.x > part.share(sample, -0.5F) ? metal::max(stretch.x, sample == 0U ? part.shares.x : 0.0F)
                                                                     : part.share(sample);
            const float2 ends(places.share(part, piece), places.share(part, piece + 1U));
            const float distance = view.distance(metal::mix(float3(segment.start), float3(segment.end), at));
            return {firsts[row] - first_joint + piece, metal::saturate((at - ends.x) / (ends.y - ends.x)), station_values(distance, samples[index], segment.turn)};
        };
        const auto styled = [&](const uint ribbon) {
            const viewport_pen_stroke stroke = stroke_of(pens[segment.pen], viewport_line_state(states[index]));
            ribbons[ribbon].path = segment.chain;
            ribbons[ribbon].stroke = stroke.stroke;
            ribbons[ribbon].beneath = stroke.beneath;
            ribbons[ribbon].beneath_paint = stroke.beneath_paint;
            ribbons[ribbon].paint = stroke.paint + (segment.material < stroke.paints ? segment.material : 0U);
            ribbons[ribbon].identity = segment.object;
        };
        const uint pieces = firsts[chain.first_curve + chain.curve_count] - first_joint;
        const bool starting = parts(path.at(int(place) - 1), index) || (!path.closed && place == 0U);
        const bool ending = parts(index, path.at(int(place) + 1)) || (!path.closed && place + 1U == path.count);
        const auto whole = [&] {
            const uint ribbon = before / 2U;
            styled(ribbon);
            const packed_float4 values = anchored(false).values;
            ribbons[ribbon].start = {0U, 0.0F, values};
            ribbons[ribbon].end = {pieces - 1U, 1.0F, values};
        };
        const auto started = [&] {
            const uint ribbon = before / 2U;
            styled(ribbon);
            ribbons[ribbon].start = anchored(false);
        };
        const auto ended = [&] {
            const uint place_in_path = before + uint(starting) - first;
            const bool over_seam = path.closed && place_in_path == 0U;
            const uint ribbon = over_seam ? (first + total) / 2U - 1U : (first + place_in_path - uint(place_in_path % 2U == 0U)) / 2U;
            vector_ribbon_end end = anchored(true);
            end.piece += over_seam ? pieces : 0U;
            ribbons[ribbon].end = end;
        };
        !starting && !ending ? whole() : void();
        starting ? started() : void();
        ending ? ended() : void();
    };
    (index < count && drawn > 0U && events[index + 1U] > before) ? written() : void();
}

// --- [COUNTS]

[[kernel]] void viewport_line_totals(device viewport_line_counts& counts [[buffer(0)]],
    const device uint* const segment_starts [[buffer(1)]],
    const device uint* const sample_starts [[buffer(2)]],
    const device uint* const joint_starts [[buffer(3)]],
    const device uint* const events [[buffer(4)]],
    const device uint& chains [[buffer(5)]],
    const device uint& segments [[buffer(6)]],
    const device uint& samples [[buffer(7)]],
    const device uint& drawn [[buffer(8)]],
    constant uint& entries [[buffer(9)]]) {
    counts = {segment_starts[entries], chains, sample_starts[segments], joint_starts[segments], events[samples] / 2U, drawn};
}
