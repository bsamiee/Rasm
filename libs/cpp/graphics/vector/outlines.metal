#include <metal_stdlib>

#include "drawings.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/bezier.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "paths.h"
#include "strokes.h"
#include "tiles.h"
#include "windows.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint simd_lanes = 32U;

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto snap_to_subpixel_grid(const float2 at) -> float2 {
    constexpr float grid = float(vector_pixel_steps);
    return metal::rint(at * grid) / grid;
}

static inline auto increment_count(device uint& total, device uint& maximum) -> uint {
    const uint slot = metal::atomic_fetch_add_explicit(reinterpret_cast<device metal::atomic_uint*>(&total), 1U, metal::memory_order_relaxed);
    slot == vector_none - 1U ? metal::atomic_store_explicit(reinterpret_cast<device metal::atomic_uint*>(&maximum), uint(vector_none), metal::memory_order_relaxed) : void();
    return slot;
}

// --- [TYPES] ---------------------------------------------------------------------------

struct Tile_segment_writer {
    vector_placement placement;
    device vector_tile* tiles;
    device vector_segment* segments;
    device vector_totals& totals;
    uint capacity;
    float side;

    auto counting() const -> bool { return capacity == 0U; }

    auto tile(const int column, const int row) const -> device vector_tile& {
        const uint2 at = uint2(int2(column, row)) - placement.outline.first;
        return tiles[placement.first_tile + at.y * placement.outline.extent.x + at.x];
    }

    auto record(const int column, const int row, const Quadratic_arc arc, const float crossing) const -> void {
        device vector_tile& own = tile(column, row);
        const auto stored = [&] {
            const uint slot = metal::atomic_fetch_sub_explicit(&reinterpret_cast<device metal::atomic_uint&>(own.first), 1U, metal::memory_order_relaxed) - 1U;
            const auto written = [&] { segments[slot] = {packed_float2(arc.start), packed_float2(arc.control), packed_float2(arc.end), crossing, uint(&own - tiles)}; };
            slot < capacity ? written() : void();
        };
        counting() ? void(increment_count(own.count, totals.most)) : stored();
    }

    [[gnu::noinline]] auto monotone(const Quadratic_arc arc) const -> void {
        const int2 low = int2(placement.outline.first);
        const int2 high = low + int2(placement.outline.extent);
        const float heading = metal::sign(arc.end.y - arc.start.y);
        const float2 top = heading < 0.0F ? arc.end : arc.start;
        const float2 bottom = heading < 0.0F ? arc.start : arc.end;
        const auto cell = [&](const float2 at) { return int2(metal::clamp(metal::floor(at / side), float2(low) - 1.0F, float2(high))); };
        const int2 first = cell(top);
        const int2 last = cell(bottom);
        const int2 reach(metal::min(first.x, last.x), metal::max(first.x, last.x));
        const int2 rows(metal::max(first.y, low.y), metal::min(last.y, high.y - 1));
        const auto column_at = [&](const int row) { return metal::clamp(cell(arc.at(arc.parameters(1U, float4(float(row) * side)).x)).x, reach.x, reach.y); };
        const auto crossing_at = [&](const int column, const int row) {
            const float2 span = metal::clamp(float2(float(row), float(row + 1)) * side, top.y, bottom.y);
            return metal::clamp(arc.at(arc.parameters(0U, float4(float(column) * side)).x).y, span.x, span.y);
        };

        struct Walk {
            int row;
            int column;
            int entry;
            int exit;
        };

        const auto walked = [&](const int row, const int entry) {
            const int exit = row >= last.y ? last.x : column_at(row + 1);
            return Walk{row, metal::max(metal::min(entry, exit), low.x), entry, exit};
        };
        const Steps<3U * vector_grid_limit> cells(
            reach.x < high.x && rows.x <= rows.y ? 2U * uint(rows.y - rows.x + 1) + uint(metal::max(metal::min(reach.y, high.x - 1) - metal::max(reach.x, low.x) + 1, 0)) : 0U);
        fold(
            cells,
            walked(rows.x, rows.x == first.y ? first.x : column_at(rows.x)),
            [&](const uint, const Walk at) {
                const int least = metal::min(at.entry, at.exit);
                const int most = metal::min(metal::max(at.entry, at.exit), high.x - 1);
                const int inner = metal::max(at.entry + 1, low.x);
                const auto turned = [&] { metal::atomic_fetch_add_explicit(&reinterpret_cast<device metal::atomic_int&>(tile(inner, at.row).backdrop), int(heading), metal::memory_order_relaxed); };
                at.column == metal::max(least, low.x) && at.row > first.y&& counting() && inner < high.x ? turned() : void();
                at.column <= most ? record(at.column, at.row, arc, at.column > least ? crossing_at(at.column, at.row) : NAN) : void();
                return at.column < most ? Walk{at.row, at.column + 1, at.entry, at.exit} : walked(at.row + 1, at.exit);
            },
            [&](const Walk at) { return at.row <= rows.y; });
    }

    auto operator()(const Quadratic_arc arc) const -> void {
        const float2 rise = arc.control - arc.start;
        const float2 bend = (arc.end - arc.control) - rise;
        const float2 turns = metal::select(metal::saturate(-rise / bend), float2(0.0F), bend == 0.0F);
        const float3 cuts(metal::min(turns.x, turns.y), metal::max(turns.x, turns.y), 1.0F);
        fold(Steps<3U>(), float3(arc.start, 0.0F), [&](const uint index, const float3 from) {
            const auto piece = [&] {
                const Quadratic_arc part = arc.between(float2(from.z, cuts[index]));
                const float2 to = snap_to_subpixel_grid(part.end);
                monotone({from.xy, metal::clamp(part.control, metal::min(from.xy, to), metal::max(from.xy, to)), to});
                return float3(to, cuts[index]);
            };
            return cuts[index] > from.z ? piece() : from;
        });
    }
};

struct Outline_arc_writer {
    Region region;
    device vector_arc* arcs;
    device vector_totals& totals;
    uint capacity;
    uint shape;

    [[gnu::noinline]] auto operator()(const Quadratic_arc traced) const -> void {
        const float2 start = snap_to_subpixel_grid(traced.start);
        const float2 end = snap_to_subpixel_grid(traced.end);
        const float2 low = metal::min3(start, traced.control, end);
        const float2 high = metal::max3(start, traced.control, end);
        const float2 control = high.x < region.low.x ? 0.5F * (start + end) : traced.control;
        const auto stored = [&] {
            const uint slot = increment_count(totals.arcs, totals.most);
            slot < capacity ? void(arcs[slot] = {packed_float2(start), packed_float2(control), packed_float2(end), shape}) : void();
        };
        metal::any(low != high) && metal::all(low <= region.high) && high.y >= region.low.y ? stored() : void();
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel, required_threads_per_threadgroup(simd_lanes, 1U, 1U)]] void vector_measure(device vector_contour* const contours [[buffer(0)]],
    const device vector_curve* const curves [[buffer(1)]],
    device vector_station* const stations [[buffer(2)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]]) {
    struct Walk {
        float distance;
        uint first;
        uint last;
    };

    const uint index = grid_group(group, uint2(simd_lanes, 1U)).x;
    const vector_contour contour = contours[index];
    const uint rounds = (contour.curve_count + simd_lanes - 1U) / simd_lanes;
    const Steps<vector_contour_limit / simd_lanes> steps(rounds);
    const auto extended_at = [&](const uint at) {
        return uint(static_cast<metal::simd_vote::vote_t>(metal::simd_ballot(at < contour.curve_count && cubic_curve(curves[contour.first_curve + at]).extended())));
    };
    const Walk whole = fold(steps, Walk{0.0F, vector_none, vector_none}, [&](const uint round, const Walk held) {
        const uint base = contour.first_curve + round * simd_lanes;
        const uint at = round * simd_lanes + lane;
        const bool own = at < contour.curve_count;
        const float length = own ? Cubic_lengths::of(cubic_curve(curves[contour.first_curve + at])).whole() : 0.0F;
        const float preceding = held.distance + metal::simd_prefix_exclusive_sum(length);
        const uint extended = extended_at(at);
        const uint below = metal::extract_bits(extended, 0U, lane);
        const uint previous = below != 0U ? base + metal::numeric_limits<uint>::digits - 1U - metal::clz(below) : held.last;
        const auto placed = [&] { stations[contour.first_curve + at] = {preceding, index, previous, vector_none}; };
        own ? placed() : void();
        return Walk{
            held.distance + metal::simd_sum(length),
            held.first == vector_none && extended != 0U ? base + metal::ctz(extended) : held.first,
            extended != 0U ? base + metal::numeric_limits<uint>::digits - 1U - metal::clz(extended) : held.last
        };
    });
    const bool closed = contour.closed != 0U;
    fold(steps, closed ? whole.first : uint(vector_none), [&](const uint step, const uint held) {
        const uint round = rounds - 1U - step;
        const uint base = contour.first_curve + round * simd_lanes;
        const uint at = round * simd_lanes + lane;
        const uint extended = extended_at(at);
        const uint above = lane + 1U < simd_lanes ? extended >> (lane + 1U) : 0U;
        device vector_station& station = stations[contour.first_curve + metal::min(at, contour.curve_count - 1U)];
        const auto linked = [&] {
            station.next = above != 0U ? contour.first_curve + at + 1U + metal::ctz(above) : held;
            station.previous = closed && station.previous == vector_none ? whole.last : station.previous;
        };
        at < contour.curve_count ? linked() : void();
        return extended != 0U ? base + metal::ctz(extended) : held;
    });
    lane == 0U ? void(contours[index].length = whole.distance) : void();
}

[[kernel]] void vector_arcs(constant vector_view& view [[buffer(0)]],
    const device vector_shape* const shapes [[buffer(1)]],
    const device vector_placement* const placements [[buffer(2)]],
    device vector_totals& totals [[buffer(3)]],
    device vector_arc* const arcs [[buffer(4)]],
    const device vector_curve* const curves [[buffer(5)]],
    const device vector_contour* const contours [[buffer(6)]],
    const device vector_station* const stations [[buffer(7)]],
    const device vector_stroke* const strokes [[buffer(8)]],
    const device float* const dashes [[buffer(9)]],
    const device vector_width* const widths [[buffer(10)]],
    constant uint& capacity [[buffer(11)]]) {
    const uint2 position = grid_position();
    const uint at = partition_point(0U, view.shape_count, [&](const uint index) { return placements[index].preceding_curves <= position.x; }) - 1U;
    const device vector_shape& shape = shapes[at];
    const vector_placement placement = placements[at];
    const uint index = shape.first_curve + position.x - placement.preceding_curves;
    const metal::float3x2 place = transform(shape.transform);
    const Projection projection{transform(view.transform) * metal::float3x3(float3(place[0], 0.0F), float3(place[1], 0.0F), float3(place[2], 1.0F))};
    const float tolerance = metal::max(view.tolerance, 1.0F / float(vector_pixel_steps));
    const float side = float(view.tile_size);
    const float2 low = float2(placement.outline.first) * side;
    const Region region{low, low + float2(placement.outline.extent) * side};
    const Outline_arc_writer sink{region, arcs, totals, capacity, at};
    const auto filled = [&] {
        const vector_contour contour = contours[stations[index].contour];
        const Cubic_curve curve = cubic_curve(curves[index]);
        fill_outline(curve, projection, region, tolerance, sink);
        index + 1U == contour.first_curve + contour.curve_count ? emit_line(projection.point(curve.end), projection.point(float2(curves[contour.first_curve].start)), sink) : void();
    };
    const auto stroked = [&] { stroke_outline(Outline_source{curves, contours, stations, dashes, widths}, strokes[shape.stroke], index, position.y, at, projection, region, tolerance, sink); };
    const bool line = shape.stroke != vector_none;
    metal::all(placement.outline.extent > 0U) && (line || position.y == 0U) ? (line ? stroked() : filled()) : void();
}

[[kernel]] void vector_segments(constant vector_view& view [[buffer(0)]],
    const device vector_placement* const placements [[buffer(2)]],
    device vector_tile* const tiles [[buffer(3)]],
    device vector_segment* const segments [[buffer(4)]],
    const device vector_arc* const arcs [[buffer(5)]],
    device vector_totals& totals [[buffer(6)]]) {
    const uint index = grid_index().x;
    const auto placed = [&] {
        const vector_arc arc = arcs[index];
        const Tile_segment_writer sink{placements[arc.shape], tiles, segments, totals, view.segment_capacity, float(view.tile_size)};
        sink({float2(arc.start), float2(arc.control), float2(arc.end)});
    };
    index < totals.arcs ? placed() : void();
}
