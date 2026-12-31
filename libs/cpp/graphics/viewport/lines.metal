#include <metal_stdlib>

#include "graphics/scheduling/ordering.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/vector/chains.hxx"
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

    static auto of(const device viewport_body& body, const graphics::viewport::Placement& placement, const uint face) -> Triangle {
        const auto point = [&](const uint corner) { return placement.point(body.corner(3U * face + corner)); };
        const auto normal = [&](const uint corner) { return safe_normalize(placement.outward(body.normal(3U * face + corner))); };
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

    auto turning() const -> float { return turns() ? facing.x / (facing.x - facing.y) : 0.0F; }
};

struct Level_steps {
    int3 above;

    static auto of(const viewport_level level, const float3 values) -> Level_steps {
#pragma METAL fp math_mode(safe)
        const auto crossed = [&] {
            const float3 risen = values - level.first;
            const float3 steps = metal::isinf(level.interval) ? metal::select(float3(-1.0F), float3(0.0F), risen >= 0.0F) : metal::floor(risen / level.interval);
            return int3(metal::clamp(steps, -1.0F, float(metal::min(level.count, uint(viewport_most_steps))) - 1.0F));
        };
        return {level.count > 0U && level.interval > 0.0F && metal::isfinite(level.first) && present(values) ? crossed() : int3(-1)};
    }

    auto lowest() const -> int { return metal::min3(above.x, above.y, above.z); }

    auto count() const -> uint { return uint(metal::max3(above.x, above.y, above.z) - lowest()); }
};

struct Line_source {
    const device viewport_body* bodies;
    const device viewport_topology* topologies;
    constant viewport_lines* lines;
    constant viewport_pen* pens;
    constant viewport_level* levels;

    template <typename Visit>
    auto each_line(const uint index, const Visit& visit) const -> uint {
        const bool edge = index < lines->edges;
        const uint row = edge ? index : index - lines->edges;
        const auto first = [&](const uint at) { return edge ? topologies[at].first_edge : topologies[at].first_triangle; };
        const uint after = partition_point(0U, lines->bodies, [&](const uint at) { return first(at) <= row; });
        const auto drawn = [&] {
            const uint number = after - 1U;
            const uint place = row - first(number);
            const device viewport_body& body = bodies[number];
            const device viewport_topology& topology = topologies[number];
            const uint vertices = metal::subsat(after < lines->bodies ? topologies[after].first_vertex : lines->vertices, topology.first_vertex);
            const uint faces = metal::subsat(after < lines->bodies ? topologies[after].first_triangle : lines->triangles, topology.first_triangle);
            const auto covers = [&](const uint face) {
                const uint at = 3U * face;
                return face < faces && face <= (~0U - 2U) / 3U && body.draws(face) && body.triangles != nullptr && topology.sides != nullptr
                       && metal::max3(body.triangles[at], body.triangles[at + 1U], body.triangles[at + 2U]) < vertices;
            };
            const auto beside = [&] {
                const viewport_edge held = topology.edges[place];
                const auto attached = [&](const uint face) { return face == viewport_none || covers(face); };
                return metal::max(held.ends[0], held.ends[1]) < vertices && attached(held.faces[0]) && attached(held.faces[1]) ? of_edge(number, place, held, visit) : 0U;
            };
            return body.positions == nullptr ? 0U : edge ? (topology.edges != nullptr && place < topology.drawn_edges ? beside() : 0U) : covers(place) ? of_triangle(number, place, visit) : 0U;
        };
        return after > 0U ? drawn() : 0U;
    }

private:
    template <typename Kinds>
    auto pen_of(const Kinds kinds) const -> Kinds {
        struct Choice {
            Kinds rank;
            Kinds pen;
        };

        return fold(Steps<viewport_most_pens>(lines->pens), Choice{Kinds(metal::ctz(0U)), Kinds(viewport_none)}, [&](const uint index, const Choice held) {
            const Kinds rank = metal::ctz(uint(pens[index].kinds) & kinds);
            return Choice{metal::min(rank, held.rank), metal::select(held.pen, Kinds(index), rank < held.rank)};
        }).pen;
    }

    auto left_by(const float3 start, const float3 end, const uint own) const -> float4 {
        constant viewport_section& section = lines->section;
        const graphics::viewport::Span span = graphics::viewport::Span::within(section.cut, start, end - start, {0.0F, 1.0F}, section.tolerance, own);
        const float2 shared = span.first < span.last ? float2(span.first, span.last) : float2(0.0F);
        return section.cut.notched != 0U && section.cut.count > 0U && own == 0U ? float4(0.0F, shared, 1.0F) : float4(shared, float2(0.0F));
    }

    template <typename Visit>
    auto of_edge(const uint number, const uint place, const viewport_edge edge, const Visit& visit) const -> uint {
        const device viewport_body& body = bodies[number];
        const device viewport_topology& topology = topologies[number];
        const graphics::viewport::Placement placement = graphics::viewport::Placement::of(body);
        const float3 start = placement.point(float3(body.positions[edge.ends[0]]));
        const float3 end = placement.point(float3(body.positions[edge.ends[1]]));
        const auto flagged = [](const viewport_line_flags kind, const bool held) { return held ? uint(kind) : 0U; };
        const uint marked = flagged(viewport_line_flags_mark, topology.marks != nullptr && topology.marks[place] != 0U);
        const auto drawn = [&](const uint rank, const float2 shares, const uint2 ends, const uint kinds, const uint pen, const float turn, const viewport_identity identity) {
            const float3 from = metal::mix(start, end, shares.x);
            const float3 to = metal::mix(start, end, shares.y);
            const float4 kept = left_by(from, to, 0U);
            const uint count = uint(pen != viewport_none && shares.x < shares.y && metal::any(kept.xz < kept.yw) && metal::any(from != to));
            visit(rank, count, [&](const uint) -> viewport_segment {
                return {from, to, kept, turn, 0.0F, viewport_line_flags(kinds), pen, identity.object, identity.material, number, place, viewport_none, 0U, viewport_none, {ends.x, ends.y}};
            });
            return rank + count;
        };
        const uint2 whole(edge.ends[0], edge.ends[1]);
        const auto open = [&] {
            const uint face = metal::min(edge.faces[0], edge.faces[1]);
            const uint kinds = uint(viewport_line_flags_boundary) | marked;
            return drawn(0U, float2(0.0F, 1.0F), whole, kinds, pen_of(kinds), 0.0F, face != viewport_none ? body.identity(face) : viewport_identity{body.object, body.material, 0U});
        };
        const auto folded = [&] {
            const graphics::viewport::View view = graphics::viewport::View::from(lines->section.camera);
            const auto side = [&](const uint face) -> Edge_side {
                const Triangle triangle = Triangle::of(body, placement, face);
                const uint3 sides(topology.sides[face]);
                const int corner = sides.x == place ? 0 : sides.y == place ? 1 : 2;
                const int far = (corner + 1) % 3;
                const bool along = metal::all(triangle.points[corner] == start);
                const auto cosine = [&](const int at) { return metal::dot(triangle.normals[at], view.toward_eye(triangle.points[at])); };
                const float3 heading = triangle.points[far] - triangle.points[corner];
                return {
                    safe_normalize(triangle.normals[corner] + triangle.normals[far]),
                    placement.mirrored ? -heading : heading,
                    float2(cosine(along ? corner : far), cosine(along ? far : corner)),
                    body.identity(face)
                };
            };
            const Edge_side first = side(edge.faces[0]);
            const Edge_side second = side(edge.faces[1]);
            const float angle = graphics::viewport::angle_between(first.normal, second.normal);
            const float turn = metal::copysign(angle, metal::dot(metal::cross(first.normal, second.normal), first.heading));
            const uint plain = marked
                               | flagged(viewport_line_flags_object, first.identity.object != second.identity.object)
                               | flagged(viewport_line_flags_material, first.identity.material != second.identity.material)
                               | flagged(viewport_line_flags_crease, angle > lines->crease);
            const uint turned = plain | uint(viewport_line_flags_contour);
            const uint2 choices = pen_of(uint2(plain, turned));
            const float2 turning(first.turning(), second.turning());
            const bool ordered = turning.x <= turning.y;
            const bool parted = (first.turns() || second.turns()) && !(first.turns() && second.turns() && metal::abs(turning.x - turning.y) <= 0x1p-10F);
            const bool split = parted && choices.x != choices.y;
            const uint2 faces = uint2(edge.faces[0], edge.faces[1]) | uint(viewport_turning);
            const float4 places(0.0F, split ? (ordered ? turning : turning.yx) : float2(0.0F), 1.0F);
            const uint4 marks(whole.x, split ? (ordered ? faces : faces.yx) : uint2(whole.x), whole.y);
            return fold(Steps<3U>(split ? 3U : 1U), 0U, [&](const uint step, const uint rank) {
                const uint part = split ? step : 2U;
                const float2 shares(places[part], places[part + 1U]);
                const uint2 ends(shares.x == 0.0F ? whole.x : marks[part], marks[part + 1U]);
                const float middle = 0.5F * (shares.x + shares.y);
                const bool outline = split ? first.seen(middle) != second.seen(middle) : parted || (first.seen(0.0F) != second.seen(0.0F) && !first.turns());
                const viewport_identity identity = second.seen(middle) && !first.seen(middle) ? second.identity : first.identity;
                return drawn(rank, shares, ends, outline ? turned : plain, outline ? choices.y : choices.x, turn, identity);
            });
        };
        return edge.faces[0] != viewport_none && edge.faces[1] != viewport_none ? folded() : open();
    }

    template <typename Visit>
    auto of_triangle(const uint number, const uint face, const Visit& visit) const -> uint {
        const device viewport_body& body = bodies[number];
        const device viewport_topology& topology = topologies[number];
        constant viewport_section& section = lines->section;
        const graphics::viewport::View view = graphics::viewport::View::from(section.camera);
        const Triangle triangle = Triangle::of(body, graphics::viewport::Placement::of(body), face);
        const viewport_identity own = body.identity(face);
        const uint3 sides(topology.sides[face]);
        return fold(Steps<viewport_most_levels>(lines->levels), 0U, [&](const uint row, const uint rank) {
            const viewport_level level = levels[row];
            const float4 light(level.light);
            const auto each_corner = [&](const auto value) { return float3(value(0), value(1), value(2)); };
            const auto measured = [&] {
                switch (level.field) {
                case viewport_field_distance: {
                    const viewport_plane plane = level.cut > 0U ? viewport_plane(section.cut.planes[level.cut - 1U]) : level.plane;
                    return each_corner([&](const int corner) { return plane.beyond(triangle.points[corner]); }) + (level.cut > 0U ? section.tolerance : 0.0F);
                }
                case viewport_field_facing:
                    return each_corner([&](const int corner) { return metal::dot(triangle.normals[corner], view.toward_eye(triangle.points[corner])); });
                case viewport_field_light:
                    return each_corner([&](const int corner) { return metal::dot(triangle.normals[corner], safe_normalize(light.xyz - light.w * triangle.points[corner])); });
                case viewport_field_attribute:
                    return topology.attributes != nullptr ? each_corner([&](const int corner) { return topology.attributes[body.triangles[3U * face + uint(corner)]]; }) : float3(NAN);
                }
            };
            const float3 values = level.cut <= section.cut.count ? measured() : float3(NAN);
            const Level_steps steps = Level_steps::of(level, values);
            const bool chosen = level.material == viewport_every_surface || level.material == own.material;
            const uint pen = chosen ? pen_of(uint(level.kind)) : uint(viewport_none);
            const uint count = pen != viewport_none ? steps.count() : 0U;
            visit(rank, count, [&](const uint at) -> viewport_segment {
                const int step = steps.lowest() + 1 + int(at);
                const float value = step == 0 ? level.first : metal::fma(float(step), level.interval, level.first);
                const graphics::viewport::Crossing met = graphics::viewport::Crossing::of(triangle.points, values - value, steps.above >= step);
                const uint2 ends(sides[met.sides.x], sides[met.sides.y]);
                const float3 depths = view.forward * triangle.points;
                return {
                    met.start,
                    met.end,
                    ends.x == ends.y ? float4(0.0F) : left_by(met.start, met.end, level.cut),
                    0.0F,
                    level.field == viewport_field_facing ? metal::max3(depths.x, depths.y, depths.z) - metal::min3(depths.x, depths.y, depths.z) : 0.0F,
                    level.kind,
                    pen,
                    own.object,
                    level.cut > 0U && body.cut_material != viewport_none ? body.cut_material : own.material,
                    number,
                    face,
                    row,
                    uint(step),
                    viewport_none,
                    {ends.x, ends.y}
                };
            });
            return rank + count;
        });
    }
};

struct Drawn_part {
    float2 from;
    float2 to;
    float2 shares;
    float2 weights;
    uint count;

    static auto of(const graphics::viewport::View& view, const device viewport_segment& segment, constant viewport_lines& lines) -> Drawn_part {
        const float3 start(segment.start);
        const float3 end(segment.end);
        const float3 first = (view.projection * float4(start, 1.0F)).xyw;
        const float3 last = (view.projection * float4(end, 1.0F)).xyw;
        const float2 wide = 1.0F + 2.0F * lines.margin / view.extent;
        const float2 aside = 2.0F * lines.reach / (view.extent * float2(metal::length(view.screen[0]), metal::length(view.screen[1])));
        const auto inside = [&](const float3 at) { return float4(at.z * wide + aside - at.xy, at.z * wide + aside + at.xy); };
        const float4 heads = inside(first);
        const float4 rates = inside(last) - heads;
        const graphics::viewport::Span ahead = graphics::viewport::Span{0.0F, 1.0F}.clipped(view.distance(start) - view.near, metal::dot(end - start, view.forward), 0U);
        const graphics::viewport::Span span = fold(Steps<4U>(), ahead, [&](const uint side, const graphics::viewport::Span held) { return held.clipped(heads[side], rates[side], 0U); });
        const float2 kept(span.first, span.last);
        const auto clipped = [&]() -> Drawn_part {
            const auto pixel = [&](const float share) {
                const float3 at = metal::mix(first, last, share);
                return graphics::shading::ndc_to_pixel(at.xy / at.z, view.extent);
            };
            const float2 begun = pixel(kept.x);
            const float2 ended = pixel(kept.y);
            const float wanted = metal::clamp(metal::ceil(metal::distance(begun, ended) / lines.spacing), 1.0F, float(viewport_most_samples));
            return {begun, ended, kept, metal::mix(float2(first.z), float2(last.z), kept), uint(wanted)};
        };
        return kept.x < kept.y ? clipped() : Drawn_part{float2(0.0F), float2(0.0F), float2(0.0F), float2(1.0F), 1U};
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

    auto at(const uint place, const int offset) const -> uint {
        const uint step = uint(metal::abs(offset));
        const uint room = offset < 0 ? place : count - 1U - place;
        const uint remaining = step <= room ? room - step : closed ? count - 1U - (step - room - 1U) % count : 0U;
        return first + (offset < 0 ? remaining : count - 1U - remaining);
    }
};

struct Run {
    ushort state;
    bool starting;
    bool ending;
};

static_assert(sizeof(Run) == sizeof(uint));

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto junction_key(const device viewport_segment& segment, const device viewport_topology& topology, constant viewport_lines& lines, const uint corner) -> uint {
    return segment.pen * lines.vertices + topology.first_vertex + corner + 1U;
}

template <typename Held>
static inline auto junction_of(const uint key, const uint last, const Held held_in) -> uint {
    constexpr uint most_probes = 512U;

    struct Probe {
        uint row;
        bool found;
    };

    const auto probed = [&](const uint, const Probe at) {
        const uint held = held_in(at.row);
        return Probe{held == key || held == 0U ? at.row : (at.row + 1U) & last, held == key};
    };
    const Probe met = fold(Steps<most_probes>(), Probe{shading_mixed_word(key) & last, false}, probed, [](const Probe at) { return !at.found; });
    return met.found ? met.row : uint(viewport_none);
}

static inline auto row_holding(const device uint* const starts, const uint rows, const uint index) -> uint {
    return partition_point(0U, rows, [&](const uint row) { return starts[row + 1U] <= index; });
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

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [SEGMENTS]

[[kernel]] void viewport_lines_counted(device uint* const counts [[buffer(0)]],
    const device viewport_body* const bodies [[buffer(1)]],
    const device viewport_topology* const topologies [[buffer(2)]],
    constant viewport_lines* const lines [[buffer(3)]],
    constant viewport_pen* const pens [[buffer(4)]],
    constant viewport_level* const levels [[buffer(5)]]) {
    const uint index = grid_index().x;
    counts[index] = Line_source{bodies, topologies, lines, pens, levels}.each_line(index, [](const uint, const uint, const auto&) {});
}

[[kernel]] void viewport_lines_found(device viewport_segment* const segments [[buffer(0)]],
    const device uint* const starts [[buffer(1)]],
    const device uint& used [[buffer(2)]],
    const device viewport_body* const bodies [[buffer(3)]],
    const device viewport_topology* const topologies [[buffer(4)]],
    constant viewport_lines* const lines [[buffer(5)]],
    constant viewport_pen* const pens [[buffer(6)]],
    constant viewport_level* const levels [[buffer(7)]]) {
    const uint index = grid_index().x;
    const uint first = starts[index];
    const auto written = [&](const uint rank, const uint count, const auto& made) { each(Steps<viewport_most_steps>(count), [&](const uint at) { segments[first + rank + at] = made(at); }); };
    used > 0U && starts[index + 1U] > first ? void(Line_source{bodies, topologies, lines, pens, levels}.each_line(index, written)) : void();
}

// --- [CHAINS]

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_junctions(device viewport_junction* const junctions [[buffer(0)]],
    const device viewport_segment* const segments [[buffer(1)]],
    const device viewport_topology* const topologies [[buffer(2)]],
    constant uint& count [[buffer(3)]],
    constant viewport_lines& lines [[buffer(4)]],
    constant uint& last [[buffer(5)]],
    const uint number [[thread_position_in_grid]]) {
    const auto joined = [&] {
        const device viewport_segment& segment = segments[number];
        const auto join = [&](const uint end) {
            const auto met = [&] {
                const uint key = junction_key(segment, topologies[segment.body], lines, end);
                const uint row = junction_of(key, last, [&](const uint at) {
                    uint held = 0U;
                    return metal::atomic_compare_exchange_weak_explicit(&junctions[at].key, &held, key, metal::memory_order_relaxed, metal::memory_order_relaxed) ? key : held;
                });
                const auto added = [&] {
                    metal::atomic_fetch_add_explicit(&junctions[row].lines, 1U, metal::memory_order_relaxed);
                    metal::atomic_fetch_add_explicit(&junctions[row].total, number, metal::memory_order_relaxed);
                };
                row != viewport_none ? added() : void();
            };
            (end & viewport_turning) == 0U ? met() : void();
        };
        join(segment.ends[0]);
        join(segment.ends[1]);
    };
    const bool edge = number < count && segments[number].level == viewport_none;
    edge ? joined() : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_links(device Chain_link* const links [[buffer(0)]],
    const device viewport_segment* const segments [[buffer(1)]],
    const device viewport_junction* const junctions [[buffer(2)]],
    const device uint* const starts [[buffer(3)]],
    const device viewport_body* const bodies [[buffer(4)]],
    const device viewport_topology* const topologies [[buffer(5)]],
    constant uint& count [[buffer(6)]],
    constant viewport_lines& lines [[buffer(7)]],
    constant uint& last [[buffer(8)]],
    const uint number [[thread_position_in_grid]]) {
    const auto linked = [&] {
        const device viewport_segment& segment = segments[number];
        const device viewport_topology& topology = topologies[segment.body];
        const auto across_vertex = [&](const uint at) {
            const uint key = junction_key(segment, topology, lines, at);
            const uint row = junction_of(key, last, [&](const uint held) { return metal::atomic_load_explicit(&junctions[held].key, metal::memory_order_relaxed); });
            const auto met = [&] {
                const uint other = metal::atomic_load_explicit(&junctions[row].total, metal::memory_order_relaxed) - number;
                return metal::atomic_load_explicit(&junctions[row].lines, metal::memory_order_relaxed) == 2U ? 2U * other + uint(segments[other].ends[0] != at) : uint(vector_none);
            };
            return row != viewport_none ? met() : uint(vector_none);
        };
        const auto length_of = [&](const uint at) {
            const device viewport_body& body = bodies[segment.body];
            const graphics::viewport::Placement placement = graphics::viewport::Placement::of(body);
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
        const auto any_of = [&](const device uint* const row, const uint mark, const uint edge, const float3 point) {
            return fold(
                Steps<viewport_most_levels * viewport_most_steps>(row[1] - row[0]),
                uint(vector_none),
                [&](const uint rank, const uint) { return touching(row[0] + rank, mark, edge, point); },
                [](const uint way) { return way == vector_none; });
        };
        const auto of_face = [&](const uint face) { return starts + lines.edges + topology.first_triangle + face; };
        const auto across_edge = [&](const uint at, const float3 point) {
            const viewport_edge edge = topology.edges[at];
            const uint beside = edge.faces[0] == segment.place ? edge.faces[1] : edge.faces[1] == segment.place ? edge.faces[0] : uint(viewport_none);
            const auto met = [&] {
                const auto place = [](const device viewport_segment& held) { return held.level * viewport_most_steps + held.step; };
                const device uint* const row = of_face(beside);
                const uint other = partition_point(row[0], row[1], [&](const uint held) { return place(segments[held]) < place(segment); });
                return other < row[1] && place(segments[other]) == place(segment) ? touching(other, at, at, point) : uint(vector_none);
            };
            const uint smooth = beside != viewport_none ? met() : uint(vector_none);
            return smooth == vector_none && at < topology.drawn_edges ? any_of(starts + topology.first_edge + at, viewport_turning | segment.place, at, point) : smooth;
        };
        const auto onward = [&](const uint at, const float3 point) {
            return segment.level != viewport_none  ? across_edge(at, point)
                   : (at & viewport_turning) != 0U ? any_of(of_face(at & ~uint(viewport_turning)), segment.place, segment.place, point)
                                                   : across_vertex(at);
        };
        const uint back = onward(segment.ends[0], float3(segment.start));
        links[number] = {back == vector_none ? back : back ^ 1U, onward(segment.ends[1], float3(segment.end))};
    };
    number < count ? linked() : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_order(device viewport_segment* const ordered [[buffer(0)]],
    const device viewport_segment* const segments [[buffer(1)]],
    const device Chain_place* const places [[buffer(2)]],
    constant uint& count [[buffer(3)]],
    const uint number [[thread_position_in_grid]]) {
    const auto placed = [&] {
        const Chain_place found = places[number];
        const viewport_segment held = segments[number];
        viewport_segment segment = held;
        const auto reverse = [&] {
            segment.start = held.end;
            segment.end = held.start;
            segment.ends[0] = held.ends[1];
            segment.ends[1] = held.ends[0];
            segment.kept = packed_float4(1.0F - float4(held.kept).wzyx);
        };
        (found.place & 1U) != 0U ? reverse() : void();
        segment.chain = found.contour;
        ordered[found.place / 2U] = segment;
    };
    number < count ? placed() : void();
}

// --- [SAMPLES]

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_sample_counts(device uint* const counts [[buffer(0)]],
    const device viewport_segment* const segments [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    constant viewport_lines& lines [[buffer(3)]],
    const uint row [[thread_position_in_grid]]) {
    row < count ? void(counts[row] = Drawn_part::of(graphics::viewport::View::from(lines.section.camera), segments[row], lines).count) : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_samples(device viewport_line_sample* const samples [[buffer(0)]],
    const device viewport_segment* const segments [[buffer(1)]],
    const device uint* const starts [[buffer(2)]],
    constant uint& rows [[buffer(3)]],
    const device viewport_body* const bodies [[buffer(4)]],
    constant uint& count [[buffer(5)]],
    constant viewport_lines& lines [[buffer(6)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(0)]],
    const metal::texture2d<uint, metal::access::read> identities [[texture(1)]],
    const metal::texture2d<float, metal::access::read> depths [[texture(2)]],
    const uint index [[thread_position_in_grid]]) {
    const auto taken = [&] {
        constexpr float farthest = 0x1p20F;
        const uint row = row_holding(starts, rows, index);
        const device viewport_segment& segment = segments[row];
        const graphics::viewport::View view = graphics::viewport::View::from(lines.section.camera);
        const Drawn_part part = Drawn_part::of(view, segment, lines);
        const uint place = index - starts[row];
        const float share = part.share(place, 0.5F);
        const float distance = view.distance(metal::mix(float3(segment.start), float3(segment.end), share));
        const float2 along = safe_normalize(part.to - part.from);
        const float2 across = metal::any(along != 0.0F) ? float2(-along.y, along.x) : float2(1.0F, 0.0F);
        const float2 middle = metal::mix(part.from, part.to, (float(place) + 0.5F) / float(part.count));
        const auto beside = [&](const float side) { return int2(metal::clamp(metal::floor(middle + side * across), float2(0.0F), view.extent - 1.0F)); };
        const graphics::viewport::Surfaces<graphics::viewport::View> surfaces{view, positions, {}, identities, depths};
        const auto named = [&](const float side) { return viewport_identity_unpacked(surfaces.named(uint2(beside(side)))); };
        const float reached = metal::max(surfaces.distance(beside(-1.0F)), surfaces.distance(beside(1.0F)));
        const float behind = metal::min(reached - distance, farthest);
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
    constant viewport_lines& lines [[buffer(7)]],
    const uint index [[thread_position_in_grid]]) {
    const auto placed = [&] {
        const uint row = row_holding(firsts, rows, index);
        const uint joint = index - firsts[row];
        const device viewport_segment& segment = segments[row];
        const graphics::viewport::View view = graphics::viewport::View::from(lines.section.camera);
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

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_states(device Run* const states [[buffer(0)]],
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
        const uint place = index - path.first;
        const int reach = int(metal::min(lines.steadied, most_steadied));
        const uint3 choices(viewport_line_state_shown, viewport_line_state_hidden, viewport_line_state_within);
        const auto vote = [&](const int offset) { return uint3(uint(samples[path.at(place, offset)].state) == choices); };
        const uint3 votes = fold(Steps<2U * most_steadied + 1U>(uint(2 * reach + 1)), uint3(0U), [&](const uint step, const uint3 held) { return held + vote(int(step) - reach); });
        const auto state = [&](const int offset) {
            const uint own = uint(samples[path.at(place, offset)].state);
            const auto steadied = [&] {
                const uint3 around = offset == 0 ? votes : votes - vote(-offset * reach) + vote(offset * (reach + 1));
                const uint most = metal::max3(around.x, around.y, around.z);
                const uint voted = around[own - 1U] == most ? own : choices[around.x == most ? 0U : around.y == most ? 1U : 2U];
                return stroke_of(pen, viewport_line_state(voted)).stroke != viewport_none ? voted : uint(viewport_line_state_gone);
            };
            return own != viewport_line_state_gone ? steadied() : own;
        };
        const uint own = state(0);
        const bool starting = own != 0U && ((!path.closed && place == 0U) || samples[index].entered != 0U || own != state(-1));
        const bool ending = own != 0U && ((!path.closed && place + 1U == path.count) || samples[path.at(place, 1)].entered != 0U || own != state(1));
        starting || ending ? metal::atomic_store_explicit(&parted[segment.chain], 1U, metal::memory_order_relaxed) : void();
        return Run{ushort(own), starting, ending};
    };
    const auto written = [&] {
        const Run run = joined > 0U && samples[index].state != viewport_line_state_gone ? read() : Run{};
        states[index] = run;
        events[index] = uint(run.starting) + uint(run.ending);
    };
    index < count ? written() : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_rounds(device uint* const events [[buffer(0)]],
    const device uint* const parted [[buffer(1)]],
    const device Run* const states [[buffer(2)]],
    const device uint* const starts [[buffer(3)]],
    const device vector_contour* const chains [[buffer(4)]],
    constant uint& joined [[buffer(5)]],
    constant uint& count [[buffer(6)]],
    const uint row [[thread_position_in_grid]]) {
    const auto rounded = [&] {
        const uint first = starts[chains[row].first_curve];
        parted[row] == 0U && states[first].state != 0U ? void(events[first] = 2U) : void();
    };
    joined > 0U && row < count ? rounded() : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void viewport_line_ribbons(device vector_ribbon* const ribbons [[buffer(0)]],
    device metal::atomic_uint& overflow [[buffer(1)]],
    const device Run* const states [[buffer(2)]],
    const device uint* const events [[buffer(3)]],
    const device viewport_line_sample* const samples [[buffer(4)]],
    const device viewport_segment* const segments [[buffer(5)]],
    const device uint* const starts [[buffer(6)]],
    const device uint* const firsts [[buffer(7)]],
    const device vector_contour* const chains [[buffer(8)]],
    constant uint& rows [[buffer(9)]],
    constant uint& drawn [[buffer(10)]],
    constant uint& count [[buffer(11)]],
    constant viewport_lines& lines [[buffer(12)]],
    constant viewport_pen* const pens [[buffer(13)]],
    const uint index [[thread_position_in_grid]]) {
    const auto written = [&] {
        const uint before = events[index];
        const uint row = row_holding(starts, rows, index);
        const device viewport_segment& segment = segments[row];
        const vector_contour chain = chains[segment.chain];
        const Path_samples path = Path_samples::of(chain, starts);
        const uint first_joint = firsts[chain.first_curve];
        const Run run = states[index];
        const uint first = events[path.first];
        const graphics::viewport::View view = graphics::viewport::View::from(lines.section.camera);
        const Drawn_part part = Drawn_part::of(view, segment, lines);
        const Joint_places places = Joint_places::of(part.count, lines.stations);
        const uint sample = index - starts[row];
        const uint piece = places.piece_of(sample);
        const float4 kept(segment.kept);
        const float2 stretch = part.share(sample, 0.5F) < kept.y ? kept.xy : kept.zw;
        const float2 ends(places.share(part, piece), places.share(part, piece + 1U));
        const auto anchored = [&](const bool ending) -> vector_ribbon_end {
            const float at = ending ? stretch.y < part.share(sample, 1.5F) ? metal::min(stretch.y, sample + 1U == part.count ? part.shares.y : 1.0F) : part.share(sample + 1U)
                             : stretch.x > part.share(sample, -0.5F) ? metal::max(stretch.x, sample == 0U ? part.shares.x : 0.0F)
                                                                     : part.share(sample);
            const float distance = view.distance(metal::mix(float3(segment.start), float3(segment.end), at));
            return {firsts[row] - first_joint + piece, metal::saturate((at - ends.x) / (ends.y - ends.x)), station_values(distance, samples[index], segment.turn)};
        };
        const uint pieces = firsts[chain.first_curve + chain.curve_count] - first_joint;
        const bool rounded = !run.starting && !run.ending;
        const auto started = [&] {
            const uint ribbon = before / 2U;
            const viewport_pen_stroke stroke = stroke_of(pens[segment.pen], viewport_line_state(run.state));
            const vector_ribbon_end start = anchored(false);
            ribbons[ribbon].path = segment.chain;
            ribbons[ribbon].stroke = stroke.stroke;
            ribbons[ribbon].beneath = stroke.beneath;
            ribbons[ribbon].beneath_paint = stroke.beneath_paint;
            ribbons[ribbon].paint = stroke.paint + (segment.material < stroke.paints ? segment.material : 0U);
            ribbons[ribbon].identity = segment.object;
            ribbons[ribbon].lean = packed_float2(0.0F);
            ribbons[ribbon].start = rounded ? vector_ribbon_end{0U, 0.0F, start.values} : start;
            rounded ? void(ribbons[ribbon].end = vector_ribbon_end{pieces - 1U, 1.0F, start.values}) : void();
        };
        const auto ended = [&] {
            const uint at = before + uint(run.starting);
            const bool over_seam = path.closed && at == first;
            const uint ribbon = ((over_seam ? events[path.first + path.count] : at) - 1U) / 2U;
            const vector_ribbon_end end = anchored(true);
            const ulong last = ulong(end.piece) + (over_seam ? pieces : 0U);
            last <= UINT_MAX ? void(ribbons[ribbon].end = {uint(last), end.share, end.values}) : metal::atomic_store_explicit(&overflow, 1U, metal::memory_order_relaxed);
        };
        run.starting || rounded ? started() : void();
        run.ending ? ended() : void();
    };
    (index < count && drawn > 0U && events[index + 1U] > events[index]) ? written() : void();
}

// --- [COUNTS]

[[kernel]] void viewport_line_totals(device viewport_line_counts& counts [[buffer(0)]],
    const device Chain_count& segments [[buffer(1)]],
    const device Chain_count& chains [[buffer(2)]],
    const device Chain_count& samples [[buffer(3)]],
    const device Chain_count& joints [[buffer(4)]],
    const device Chain_count& ribbons [[buffer(5)]],
    const device uint& overflow [[buffer(6)]]) {
    const Chain_count runs = overflow != 0U ? Chain_count{0U, uint(vector_none)} : Chain_count(ribbons);
    counts = {segments.needed, chains.held, samples.needed, joints.needed, runs.needed, runs.held, 1U, 1U};
}
