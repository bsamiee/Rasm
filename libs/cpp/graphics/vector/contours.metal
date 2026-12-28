#include <metal_stdlib>

#include "chains.hpp"
#include "contours.h"
#include "contours.hpp"
#include "graphics/scheduling/ordering.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "paths.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant int cell_edges = 4;
constexpr constant metal::array<int2, cell_edges> cell_corners{{int2(0, 0), int2(1, 0), int2(1, 1), int2(0, 1)}};
constexpr constant metal::array<int2, cell_edges> cells_beside{{int2(0, -1), int2(1, 0), int2(0, 1), int2(-1, 0)}};
constexpr constant uint most_levels = 1U << 13U;
constexpr constant float most_turns = 0x1p18F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Level_set {
    constant float* values;
    int count;
    float period;

    auto passed(const float value) const -> int {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        const float turns = period > 0.0F ? metal::clamp(metal::floor((value - values[0]) / period), -most_turns, most_turns) : 0.0F;
        const float within = value - turns * period;
        return int(turns) * count + int(partition_point(0U, uint(count), [&](const uint index) { return values[index] <= within; }));
    }

    auto turns(const int number) const -> int { return (number > 0 ? number - 1 : number - count) / count; }

    auto place(const int number) const -> int { return number - 1 - turns(number) * count; }

    auto operator[](const int number) const -> float {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        return values[place(number)] + float(turns(number)) * period;
    }
};

struct Cell_end {
    int edge;
    int number;

    auto inside() const -> bool { return edge == cell_edges; }
};

struct Cell_piece {
    Cell_end far;
    bool leads;
    int place;
};

struct Field_cell {
    float4 values = float4(0.0F);
    float4 rises = float4(0.0F);
    float4 senses = float4(1.0F);
    int4 from = int4(0);
    int4 to = int4(0);
    int4 facing = int4(1);
    int4 numbering = int4(0);

    auto low() const -> int4 { return metal::min(from, to); }

    auto high() const -> int4 { return metal::max(from, to); }

    auto lowest() const -> int { return metal::min(metal::min3(from.x, from.y, from.z), metal::min(from.w, to.w)); }

    auto highest() const -> int { return metal::max(metal::max3(from.x, from.y, from.z), metal::max(from.w, to.w)); }

    // --- [NUMBERS]

    auto on_edge(const Cell_end end) const -> int { return facing[end.edge] > 0 ? end.number - numbering[end.edge] : numbering[end.edge] - end.number; }

    auto numbered(const int edge, const int number) const -> Cell_end { return {edge, facing[edge] > 0 ? number + numbering[edge] : numbering[edge] - number}; }

    // --- [CROSSINGS]

    auto crossed(const int number) const -> uint {
        const uint4 edges = uint4(number > low() && number <= high()) << uint4(0U, 1U, 2U, 3U);
        return edges.x | edges.y | edges.z | edges.w;
    }

    auto share(const Cell_end end, const Level_set levels) const -> float {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        const float4 starts = values.xywx;
        return metal::saturate(safe_div(levels[on_edge(end)] - starts[end.edge], rises[end.edge]));
    }

    auto point(const Cell_end end, const Level_set levels) const -> float2 {
        const float along = share(end, levels);
        return (end.edge & 1) == 0 ? float2(along, float(end.edge == 2)) : float2(float(end.edge == 1), along);
    }

    // --- [PAIRS]

    auto lone(const int number, const Level_set levels) const -> int {
        const uint mask = crossed(number);
        const auto nearest = [&] {
            const int missing = int(metal::ctz(~mask));
            const int first = missing == 0 ? 1 : 0;
            const int middle = missing <= 1 ? 2 : 1;
            const int last = missing == cell_edges - 1 ? 2 : 3;
            const float2 between = point({middle, number}, levels);
            return metal::distance_squared(point({first, number}, levels), between) <= metal::distance_squared(between, point({last, number}, levels)) ? last : first;
        };
        return metal::popcount(mask) == 1U ? int(metal::ctz(mask)) : nearest();
    }

    auto across(const Cell_end end, const Level_set levels) const -> int {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        const uint mask = crossed(end.number) & ~(1U << uint(end.edge));
        const auto saddled = [&] {
            const float right = values.x + rises.x;
            const float below = values.x + rises.w;
            const float4 above = float4(values.x, right, right + senses.x * rises.y, below) - levels[end.number];
            const float saddle = (above.x * above.z - above.y * above.w) * metal::sign(above.x + above.z - above.y - above.w);
            return (end.edge + ((saddle >= 0.0F) == (to[end.edge] < from[end.edge]) ? 1 : 3)) % cell_edges;
        };
        const auto paired = [&] {
            const int single = lone(end.number, levels);
            return single == end.edge ? cell_edges : int(metal::ctz(mask & ~(1U << uint(single))));
        };
        const uint others = uint(metal::popcount(mask));
        return others == 0U ? cell_edges : others == 1U ? int(metal::ctz(mask)) : others == 2U ? paired() : saddled();
    }

    auto lone_range() const -> int2 { return int2(metal::min(from.x, to.w), metal::max(from.x, to.w)); }

    auto turned() const -> bool { return facing.w < 0; }

    // --- [PIECES]

    auto pieces(const int number) const -> int {
        const int4 passed = metal::clamp(int4(number), low(), high()) - low();
        const int2 range = lone_range();
        const int alone = metal::clamp(number, range.x, range.y) - range.x;
        const int named = turned() ? metal::min(alone, (range.y - range.x + 1) / 2) : alone;
        return (passed.x + passed.y + passed.z + passed.w - alone) / 2 + named;
    }

    auto piece(const Cell_end end, const Level_set levels) const -> Cell_piece {
        const int edge = across(end, levels);
        const int2 range = lone_range();
        const int fold = turned() ? range.x + range.y + 1 - end.number : end.number;
        const int home = metal::min(end.number, fold);
        const bool falls = to[end.edge] < from[end.edge];
        const auto folded = [&] { return Cell_piece{{lone(fold, levels), fold}, end.number < fold, 0}; };
        const Cell_piece alone = edge == cell_edges && fold != end.number ? folded() : Cell_piece{{edge, end.number}, falls, 0};
        const int before = edge == cell_edges ? int(metal::popcount(crossed(home))) / 2 : crossed(end.number) == 15U ? (falls ? end.edge : edge) / 2 : 0;
        return {alone.far, alone.leads, pieces((edge == cell_edges ? home : end.number) - 1) + before};
    }
};

struct Level_crossing {
    float2 point;
    float2 inward;
};

struct Field_reader {
    metal::texture2d<float, metal::access::read> field;
    metal::texture2d<float, metal::access::read> slopes;
    Field_view view;
    Level_set levels;

    static auto of(const metal::texture2d<float, metal::access::read> field, const metal::texture2d<float, metal::access::read> slopes, constant Field_view& view, constant float* const levels)
        -> Field_reader {
        return {field, slopes, view, {levels, int(view.level_count), view.period}};
    }

    auto extent() const -> int2 { return int2(texture_extent(field)) - 1; }

    auto position(const int2 cell) const -> uint { return uint(cell.y) * uint(extent().x) + uint(cell.x); }

    auto wrapped(const float change) const -> float {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        return view.period > 0.0F ? change - view.period * metal::rint(change / view.period) : change;
    }

    static auto corners(const metal::texture2d<float, metal::access::read> picture, const int2 cell) -> metal::float4x4 {
        const auto [first, second] = clamped_pair<2, 1>(picture, cell);
        const auto [fourth, third] = clamped_pair<2, 1>(picture, cell, int2(0, 1));
        return metal::float4x4(first, second, third, fourth);
    }

    // --- [CELLS]

    [[gnu::always_inline]] auto cell(const int2 at) const -> Field_cell {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        const bool ruled = !metal::is_null_texture(slopes);
        const metal::float4x4 held = corners(field, at);
        const metal::float4x4 change = metal::transpose(ruled ? corners(slopes, at) : metal::float4x4(0.0F));
        const float4 values = float4(view.channels) * held;
        const float4 facing = change[0].xywx * change[0].yzzw + change[1].xywx * change[1].yzzw;
        const float4 senses = metal::select(float4(1.0F), float4(-1.0F), facing < 0.0F);
        const float4 near(change[0].x, change[1].y, change[0].w, change[1].x);
        const float4 far(change[0].y, change[1].z, change[0].z, change[1].w);
        const float4 expected = 0.5F * (near + senses * far);
        const float4 risen = senses * values.yzzw - values.xywx;
        const float4 turns = view.period > 0.0F ? metal::rint((risen - expected) / view.period) : float4(0.0F);
        const bool counted = present(values) && metal::all(metal::abs(turns) <= most_turns);
        const bool open = counted && metal::all(at >= 0 && at < extent()) && !(ruled && held[0].z > 1.0F);
        const auto walked = [&] {
            const int4 passed(levels.passed(values.x), levels.passed(values.y), levels.passed(values.z), levels.passed(values.w));
            const int4 sides = int4(senses);
            const int4 reached = metal::select(view.mirror - passed.yzzw, passed.yzzw, sides > 0);
            const int4 steps = reached - int4(turns) * levels.count - passed.xywx;
            const int second = sides.x;
            const int third = second * sides.y;
            const int fourth = third * sides.z;
            const int last = fourth * sides.w;
            const int right = passed.x + steps.x;
            const int opposite = right + second * steps.y;
            const int below = opposite - fourth * steps.z;
            const int back = below - last * steps.w;
            const int4 ways(1, second, fourth, last);
            const int4 starts(passed.x, right, below, back);
            const int4 numbering = metal::select(starts + passed.xywx + 1, starts - passed.xywx, ways > 0);
            return Field_cell{values, risen - turns * view.period, senses, int4(passed.x, right, opposite, below), int4(right, opposite, below, back), ways, numbering};
        };
        const Field_cell made = open ? walked() : Field_cell{};
        return made.highest() - made.lowest() <= int(most_levels) ? made : Field_cell{};
    }

    // --- [CURVES]

    auto slopes_at(const int2 at) const -> metal::array<float2, cell_edges> {
        const auto value = [&](const int2 place) { return metal::dot(float4(view.channels), clamped(field, place)); };
        const auto measured = [&](const int2 corner) {
            const auto change = [&](const int2 step) { return wrapped(value(corner + step) - value(corner)) + wrapped(value(corner) - value(corner - step)); };
            return float2(change(int2(1, 0)), change(int2(0, 1))) / float2(metal::min(corner + 1, extent()) - metal::max(corner - 1, 0));
        };
        return collected<4U>([&](const uint index) {
            const int2 corner = at + cell_corners[index];
            return metal::is_null_texture(slopes) ? measured(corner) : clamped(slopes, corner).xy;
        });
    }

    [[gnu::always_inline]] auto crossing(const int2 at, const Field_cell cell, const metal::array<float2, cell_edges> corner, const Cell_end end) const -> Level_crossing {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        constexpr metal::array<int2, cell_edges> ends{{int2(0, 1), int2(1, 2), int2(3, 2), int2(0, 3)}};
        const auto place = [&](const int number) { return shading::sample_position(uint2(at + cell_corners[uint(number)])); };
        const int2 along = ends[uint(end.edge)];
        const float share = cell.share(end, levels);
        const float2 slope = metal::mix(corner[uint(along.x)], cell.senses[end.edge] * corner[uint(along.y)], share);
        const bool falls = cell.facing[end.edge] * (cell.to[end.edge] - cell.from[end.edge]) < 0;
        const float2 heading = safe_normalize(float2(slope.y, -slope.x));
        return {place(along.x) + share * (place(along.y) - place(along.x)), falls ? heading : -heading};
    }

    auto curve(const Level_crossing start, const Level_crossing end) const -> vector_curve {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        const float2 chord = end.point - start.point;
        const float length = metal::length(chord);
        const auto handle = [&](const float2 inward, const float2 toward) { return (metal::dot(inward, toward) > 0.0F ? metal::mix(toward, length * inward, view.smoothness) : toward) / 3.0F; };
        const metal::float3x2 frame = transform(view.frame);
        const auto placed = [&](const float2 at) { return packed_float2((frame[0] * at.x + frame[1] * at.y) + frame[2]); };
        return {placed(start.point), placed(start.point + handle(start.inward, chord)), placed(end.point + handle(end.inward, -chord)), placed(end.point), 1.0F};
    }

    [[gnu::always_inline]] auto traced(const int2 at, const Field_cell cell, const metal::array<float2, cell_edges> corner, const Cell_end start, const Cell_end end) const -> vector_curve {
        const Level_crossing met = crossing(at, cell, corner, start.inside() ? end : start);
        const auto ending = [&] {
            const float2 center = float2(at) + 1.0F;
            return Level_crossing{met.point + metal::max(metal::dot(center - met.point, met.inward), 0.0F) * met.inward, -met.inward};
        };
        const Level_crossing other = start.inside() || end.inside() ? ending() : crossing(at, cell, corner, end);
        return start.inside() ? curve(other, met) : curve(met, other);
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void vector_contour_sizes(const metal::texture2d<float, metal::access::read> field [[texture(0)]],
    const metal::texture2d<float, metal::access::read> slopes [[texture(1)]],
    device uint* const sizes [[buffer(0)]],
    constant Field_view& view [[buffer(1)]],
    constant float* const levels [[buffer(2)]]) {
    const Field_reader reader = Field_reader::of(field, slopes, view, levels);
    const int2 at = int2(grid_position());
    const Field_cell cell = reader.cell(at);
    sizes[reader.position(at)] = uint(cell.pieces(cell.highest()));
}

[[kernel]] void vector_contour_pieces(const metal::texture2d<float, metal::access::read> field [[texture(0)]],
    const metal::texture2d<float, metal::access::read> slopes [[texture(1)]],
    device vector_curve* const curves [[buffer(0)]],
    device Chain_link* const links [[buffer(1)]],
    device Contour_mark* const marks [[buffer(2)]],
    device metal::atomic_uint& wrapped [[buffer(3)]],
    const device uint* const firsts [[buffer(4)]],
    constant Field_view& view [[buffer(5)]],
    constant float* const levels [[buffer(6)]]) {
    const Field_reader reader = Field_reader::of(field, slopes, view, levels);
    const int2 at = int2(grid_position());
    const int2 extent = reader.extent();
    const uint position = reader.position(at);
    const uint first = firsts[position];
    const uint last = firsts[position + 1U];
    const auto traced = [&] {
        const Field_cell cell = reader.cell(at);
        const auto corner = reader.slopes_at(at);
        const auto neighbors = collected<4U>([&](const uint edge) { return cell.from[edge] != cell.to[edge] ? reader.cell(at + cells_beside[edge]) : Field_cell{}; });
        const auto met = [&](const Cell_end end, const bool ahead) -> uint {
            const auto passed = [&] {
                const Field_cell neighbor = neighbors[uint(end.edge)];
                const Cell_piece beside = neighbor.piece(neighbor.numbered(end.edge ^ 2, cell.on_edge(end)), reader.levels);
                const auto numbered = [&] { return 2U * (firsts[reader.position(at + cells_beside[uint(end.edge)])] + uint(beside.place)) + uint(beside.leads != ahead); };
                return neighbor.highest() > neighbor.lowest() ? numbered() : uint(vector_none);
            };
            return end.inside() ? uint(vector_none) : passed();
        };
        const int lowest = cell.lowest();
        const uint numbers = uint(cell.highest() - lowest);
        each(Steps<uint(cell_edges) * most_levels>(uint(cell_edges) * numbers), [&](const uint slot) {
            const Cell_end near{int(slot) % cell_edges, lowest + 1 + int(slot) / cell_edges};
            const auto stored = [&](const Cell_piece own) {
                const Cell_end start = own.leads ? near : own.far;
                const Cell_end end = own.leads ? own.far : near;
                const uint piece = first + uint(own.place);
                const uint level = uint(reader.levels.place(near.number));
                curves[piece] = reader.traced(at, cell, corner, start, end);
                links[piece] = {met(start, false), met(end, true)};
                marks[piece] = {level, branch(position, level)};
            };
            const auto named = [&] {
                const Cell_piece own = cell.piece(near, reader.levels);
                own.leads || own.far.inside() ? stored(own) : void();
            };
            (cell.crossed(near.number) >> uint(near.edge) & 1U) != 0U ? named() : void();
        });
    };
    static_cast<void>(last < first ? metal::atomic_fetch_or_explicit(&wrapped, 1U, metal::memory_order_relaxed) : 0U);
    (last > first && firsts[uint(extent.x) * uint(extent.y)] <= view.capacity) ? traced() : void();
}

[[kernel]] void vector_contour_held(device Contour_room& room [[buffer(0)]],
    const device uint* const firsts [[buffer(1)]],
    const device uint& wrapped [[buffer(2)]],
    constant uint& cells [[buffer(3)]],
    constant uint& capacity [[buffer(4)]]) {
    const uint needed = wrapped == 0U ? firsts[cells] : uint(vector_none);
    room = {needed <= capacity ? needed : 0U, needed};
}

// --- [PATHS]

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void vector_contour_closes(
    device uint* const closes [[buffer(0)]], const device vector_contour* const contours [[buffer(1)]], constant uint& count [[buffer(2)]], const uint index [[thread_position_in_grid]]) {
    static_cast<void>(index < count ? (closes[index] = contours[index].closed) : 0U);
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void vector_contour_paths(device vector_path* const paths [[buffer(0)]],
    device vector_verb* const verbs [[buffer(1)]],
    device packed_float2* const points [[buffer(2)]],
    device uint* const levels [[buffer(3)]],
    const device Chain_place* const places [[buffer(4)]],
    const device vector_contour* const contours [[buffer(5)]],
    const device uint* const closes [[buffer(6)]],
    const device vector_curve* const curves [[buffer(7)]],
    const device Contour_mark* const marks [[buffer(8)]],
    constant uint& count [[buffer(9)]],
    constant uint& curved [[buffer(10)]],
    const uint piece [[thread_position_in_grid]]) {
    const auto written = [&](const Chain_place held) {
        const vector_contour contour = contours[held.contour];
        const uint place = held.place / 2U;
        const uint along = place - contour.first_curve;
        const uint stride = curved != 0U ? 3U : 1U;
        const uint verb = place + held.contour + closes[held.contour] + 1U;
        const uint point = held.contour + 1U + stride * place;
        const vector_curve own = curves[piece];
        const bool turned = (held.place & 1U) != 0U;
        const auto begun = [&] {
            const Contour_mark mark = marks[piece];
            paths[held.contour] = {contour.curve_count + contour.closed + 1U, 0U, mark.seed};
            levels[held.contour] = mark.level;
            verbs[verb - 1U] = vector_verb_move;
            points[point - 1U] = turned ? own.end : own.start;
        };
        const auto bent = [&] {
            points[point] = turned ? own.end_control : own.start_control;
            points[point + 1U] = turned ? own.start_control : own.end_control;
        };
        along == 0U ? begun() : void();
        curved != 0U ? bent() : void();
        verbs[verb] = curved != 0U ? vector_verb_cubic : vector_verb_line;
        points[point + stride - 1U] = turned ? own.start : own.end;
        contour.closed != 0U && along + 1U == contour.curve_count ? void(verbs[verb + 1U] = vector_verb_close) : void();
    };
    (piece < count && places[piece].contour != vector_none) ? written(places[piece]) : void();
}

[[kernel]] void vector_contour_totals(device vector_contour_counts& counts [[buffer(0)]],
    const device Contour_room& room [[buffer(1)]],
    const device uint* const starts [[buffer(2)]],
    const device uint* const firsts [[buffer(3)]],
    const device uint* const closes [[buffer(4)]],
    const device uint& contours [[buffer(5)]],
    constant uint& curved [[buffer(6)]]) {
    const uint joined = contours > 0U ? firsts[contours] : 0U;
    const uint verbs = contours > 0U ? joined + contours + closes[contours] : 0U;
    const uint points = contours + (curved != 0U ? 3U : 1U) * joined;
    counts = {room.needed, starts[room.held], verbs, points};
}
