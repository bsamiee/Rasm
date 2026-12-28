#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reservation.h"
#include "graphics/shading/primitives.h"
#include "graphics/viewport/bodies.h"
#include "graphics/viewport/lines.h"
#include "graphics/viewport/measures.h"
#include "graphics/viewport/sections.h"
#include "graphics/viewport/view.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool notched [[function_constant(viewport_section_constant_notched)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Triangle {
    metal::float3x3 points;
    metal::float3x3 normals;

    [[gnu::always_inline]] static auto of(const device viewport_body& body, const viewport::Placement placement, const uint face) -> Triangle {
        const auto point = [&](const uint corner) { return placement.point(float3(body.positions[body.triangles[3U * face + corner]])); };
        const metal::float3x3 points(point(0U), point(1U), point(2U));
        const float3 winding = metal::cross(points[1] - points[0], points[2] - points[0]);
        const float3 facet = safe_normalize(placement.mirrored ? -winding : winding);
        const auto normal = [&](const uint corner) {
            const float3 stored = body.normals != nullptr ? safe_normalize(placement.outward(float3(body.normals[3U * face + corner]))) : float3(0.0F);
            return metal::any(stored != 0.0F) ? stored : facet;
        };
        return {points, metal::float3x3(normal(0U), normal(1U), normal(2U))};
    }
};

struct Edge_side {
    float3 normal;
    float3 heading;
    viewport_identity identity;

    [[gnu::always_inline]] static auto of(const device viewport_body& body, const viewport::Placement placement, const uint3 sides, const uint edge, const uint face) -> Edge_side {
        const Triangle triangle = Triangle::of(body, placement, face);
        const uint corner = sides.x == edge ? 0U : sides.y == edge ? 1U : 2U;
        const uint far = (corner + 1U) % 3U;
        const float3 heading = triangle.points[far] - triangle.points[corner];
        return {safe_normalize(triangle.normals[corner] + triangle.normals[far]), placement.mirrored ? -heading : heading, viewport::identity_of(body, face)};
    }
};

struct Edge_reading {
    uint kinds;
    float turn;
    viewport_identity identity;
};

struct Level_steps {
    int3 above;

    auto lowest() const -> int { return metal::min3(above.x, above.y, above.z); }

    auto highest() const -> int { return metal::max3(above.x, above.y, above.z); }

    auto entry(const int step) const -> uint {
        const bool3 falling = above >= step && above.yzx < step;
        return falling.x ? 0U : falling.y ? 1U : 2U;
    }

    auto exit(const int step) const -> uint {
        const bool3 rising = above < step && above.yzx >= step;
        return rising.x ? 0U : rising.y ? 1U : 2U;
    }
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

static inline auto level_steps(constant viewport_level& level, const float3 values) -> Level_steps {
    const float3 risen = values - level.first;
    const float3 steps = metal::isinf(level.interval) ? metal::select(float3(-1.0F), float3(0.0F), risen >= 0.0F) : metal::floor(risen / level.interval);
    return {int3(metal::clamp(steps, -1.0F, float(metal::min(level.count, uint(viewport_most_steps))) - 1.0F))};
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [SEGMENTS]

[[kernel]] void viewport_edge_lines(constant viewport_section& section [[buffer(0)]],
    const device viewport_body* const bodies [[buffer(1)]],
    const device viewport_topology* const topologies [[buffer(2)]],
    constant viewport_lines& lines [[buffer(3)]],
    constant viewport_pen* const pens [[buffer(4)]],
    device metal::atomic_uint& used [[buffer(5)]],
    device viewport_segment* const segments [[buffer(6)]]) {
    const uint index = grid_index().x;
    const uint number = partition_point(0U, lines.bodies, [&](const uint at) { return topologies[at].first_edge <= index; }) - 1U;
    const device viewport_body& body = bodies[number];
    const device viewport_topology& topology = topologies[number];
    const uint place = index - topology.first_edge;
    const viewport_edge edge = topology.edges[place];
    const viewport::Placement placement = viewport::Placement::of(body);
    const float3 start = placement.point(float3(body.positions[edge.ends[0]]));
    const float3 end = placement.point(float3(body.positions[edge.ends[1]]));
    const auto folded = [&]() -> Edge_reading {
        const auto side = [&](const uint face) { return Edge_side::of(body, placement, uint3(topology.sides[face]), place, face); };
        const Edge_side first = side(edge.faces[0]);
        const Edge_side second = side(edge.faces[1]);
        const float3 eye = toward_eye(viewport::View::from(section.camera), 0.5F * (start + end));
        const bool2 seen(metal::dot(first.normal, eye) > 0.0F, metal::dot(second.normal, eye) > 0.0F);
        const float angle = viewport::angle_between(first.normal, second.normal);
        const uint kinds = flagged(viewport_line_flags_contour, seen.x != seen.y)
                           | flagged(viewport_line_flags_object, first.identity.object != second.identity.object)
                           | flagged(viewport_line_flags_material, first.identity.material != second.identity.material)
                           | flagged(viewport_line_flags_crease, angle > lines.crease);
        return {kinds, metal::copysign(angle, metal::dot(metal::cross(first.normal, second.normal), first.heading)), seen.y && !seen.x ? second.identity : first.identity};
    };
    const auto open = [&]() -> Edge_reading {
        const uint face = metal::min(edge.faces[0], edge.faces[1]);
        return {uint(viewport_line_flags_boundary), 0.0F, face != viewport_none ? viewport::identity_of(body, face) : viewport_identity{body.object, body.material, 0U}};
    };
    const Edge_reading reading = edge.faces[0] != viewport_none && edge.faces[1] != viewport_none ? folded() : open();
    const uint kinds = reading.kinds | flagged(viewport_line_flags_mark, topology.marks != nullptr && topology.marks[place] != 0U);
    const uint pen = pen_of(pens, lines.pens, kinds);
    const float4 kept = left_by(section, start, end, 0U);
    const bool drawn = pen != viewport_none && metal::any(kept.xz < kept.yw) && metal::any(start != end);
    const uint row = reserved(used, uint(drawn));
    const auto stored = [&] {
        segments[row] = {
            start, end, kept, reading.turn, viewport_line_flags(kinds), pen, reading.identity.object, reading.identity.material, number, place, viewport_none, 0U, {edge.ends[0], edge.ends[1]}
        };
    };
    drawn&& row < lines.capacity ? stored() : void();
}

[[kernel]] void viewport_level_lines(constant viewport_section& section [[buffer(0)]],
    const device viewport_body* const bodies [[buffer(1)]],
    const device viewport_topology* const topologies [[buffer(2)]],
    constant viewport_lines& lines [[buffer(3)]],
    constant viewport_pen* const pens [[buffer(4)]],
    device metal::atomic_uint& used [[buffer(5)]],
    device viewport_segment* const segments [[buffer(6)]],
    constant viewport_level* const levels [[buffer(7)]],
    device viewport_level_cell* const cells [[buffer(8)]]) {
    const uint2 index = grid_position();
    const uint number = partition_point(0U, lines.bodies, [&](const uint at) { return topologies[at].first_triangle <= index.x; }) - 1U;
    const device viewport_body& body = bodies[number];
    const device viewport_topology& topology = topologies[number];
    constant viewport_level& level = levels[index.y];
    const uint face = index.x - topology.first_triangle;
    const uint3 sides(topology.sides[face]);
    const Triangle triangle = Triangle::of(body, viewport::Placement::of(body), face);
    const auto carried = [&](const uint corner) { return topology.attributes[body.triangles[3U * face + corner]]; };
    const float3 values = level_values(level, section, triangle, topology.attributes != nullptr ? float3(carried(0U), carried(1U), carried(2U)) : float3(NAN));
    const Level_steps steps = level_steps(level, values);
    const uint pen = pen_of(pens, lines.pens, uint(level.kind));
    const uint wanted = pen != viewport_none && present(values) ? uint(steps.highest() - steps.lowest()) : 0U;
    const uint first = reserved(used, wanted);
    const uint count = metal::min(wanted, metal::subsat(lines.capacity, first));
    const uint lowest = uint(steps.lowest() + 1);
    const viewport_identity identity = viewport::identity_of(body, face);
    cells[index.y * lines.triangles + index.x] = {first, lowest, count};
    each(Steps<viewport_most_steps>(count), [&](const uint rank) {
        const uint step = lowest + rank;
        const float value = step == 0U ? level.first : metal::fma(float(step), level.interval, level.first);
        const auto crossing = [&](const uint2 rise) {
            return metal::mix(triangle.points[rise.x], triangle.points[rise.y], metal::saturate((value - values[rise.x]) / (values[rise.y] - values[rise.x])));
        };
        const uint entry = steps.entry(int(step));
        const uint exit = steps.exit(int(step));
        const float3 start = crossing(uint2((entry + 1U) % 3U, entry));
        const float3 end = crossing(uint2(exit, (exit + 1U) % 3U));
        segments[first + rank] = {
            start, end, left_by(section, start, end, level.cut), 0.0F, level.kind, pen, identity.object, identity.material, number, face, index.y, step, {sides[entry], sides[exit]}
        };
    });
}

// --- [CHAINS]

[[kernel]] void viewport_line_joints(const device viewport_topology* const topologies [[buffer(0)]],
    constant viewport_lines& lines [[buffer(1)]],
    const device viewport_segment* const segments [[buffer(2)]],
    device viewport_junction* const junctions [[buffer(3)]]) {
    const uint number = grid_index().x;
    const device viewport_segment& segment = segments[number];
    const uint first = segment.pen * lines.vertices + topologies[segment.body].first_vertex;
    each(Steps<2U>(segment.level == viewport_none ? 2U : 0U), [&](const uint end) {
        device viewport_junction& junction = junctions[first + segment.ends[end]];
        metal::atomic_fetch_add_explicit(&junction.lines, 1U, metal::memory_order_relaxed);
        metal::atomic_fetch_add_explicit(&junction.total, number, metal::memory_order_relaxed);
    });
}

[[kernel]] void viewport_line_links(const device viewport_body* const bodies [[buffer(0)]],
    const device viewport_topology* const topologies [[buffer(1)]],
    constant viewport_lines& lines [[buffer(2)]],
    const device viewport_segment* const segments [[buffer(3)]],
    device viewport_junction* const junctions [[buffer(4)]],
    const device viewport_level_cell* const cells [[buffer(5)]],
    device uint* const next [[buffer(6)]]) {
    const uint number = grid_index().x;
    const viewport_segment segment = segments[number];
    const device viewport_topology& topology = topologies[segment.body];
    const auto across_vertex = [&](const uint at) {
        device viewport_junction& junction = junctions[segment.pen * lines.vertices + topology.first_vertex + at];
        const uint other = metal::atomic_load_explicit(&junction.total, metal::memory_order_relaxed) - number;
        const bool paired = metal::atomic_load_explicit(&junction.lines, metal::memory_order_relaxed) == 2U;
        return paired ? 2U * other + uint(segments[other].ends[0] != at) : uint(viewport_none);
    };
    const auto across_edge = [&](const uint at, const float3 point) {
        const viewport_edge edge = topology.edges[at];
        const uint beside = edge.faces[0] == segment.place ? edge.faces[1] : edge.faces[1] == segment.place ? edge.faces[0] : uint(viewport_none);
        const auto entered = [&] {
            const viewport_level_cell cell = cells[segment.level * lines.triangles + topology.first_triangle + beside];
            const uint rank = segment.step - cell.lowest;
            const auto met = [&] {
                const device viewport_segment& other = segments[cell.first + rank];
                const device viewport_body& body = bodies[segment.body];
                const viewport::Placement placement = viewport::Placement::of(body);
                const bool backward = other.ends[0] != at;
                const float reach = metal::distance(placement.point(float3(body.positions[edge.ends[0]])), placement.point(float3(body.positions[edge.ends[1]])));
                const bool touching = metal::distance(float3(backward ? other.end : other.start), point) <= 0x1p-10F * reach;
                return touching ? 2U * (cell.first + rank) + uint(backward) : uint(viewport_none);
            };
            return rank < cell.count ? met() : uint(viewport_none);
        };
        return beside != viewport_none ? entered() : uint(viewport_none);
    };
    const auto onward = [&](const uint at, const float3 point) { return segment.level == viewport_none ? across_vertex(at) : across_edge(at, point); };
    next[2U * number] = onward(segment.ends[1], float3(segment.end));
    next[2U * number + 1U] = onward(segment.ends[0], float3(segment.start));
}
