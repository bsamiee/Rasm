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

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto snap_to_subpixel_grid(const float2 at) -> float2 {
    constexpr float grid = float(vector_pixel_steps);
    return metal::rint(at * grid) / grid;
}

static inline auto exceed(device uint& maximum) -> void { metal::atomic_store_explicit(reinterpret_cast<device metal::atomic_uint*>(&maximum), uint(vector_none), metal::memory_order_relaxed); }

static inline auto increment_count(device uint& total, device uint& maximum) -> uint {
    const uint slot = metal::atomic_fetch_add_explicit(reinterpret_cast<device metal::atomic_uint*>(&total), 1U, metal::memory_order_relaxed);
    slot == vector_none - 1U ? exceed(maximum) : void();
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

struct Placed_outline {
    Projection projection;
    Region region;

    static auto of(constant vector_view& view, const device vector_shape& shape, const device vector_placement& placement) -> Placed_outline {
        const metal::float3x2 place = transform(shape.transform);
        const float side = float(view.tile_size);
        const float2 low = float2(placement.outline.first) * side;
        return {{transform(view.transform) * metal::float3x3(float3(place[0], 0.0F), float3(place[1], 0.0F), float3(place[2], 1.0F))}, {low, low + float2(placement.outline.extent) * side}};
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

[[kernel]] void vector_pieces(constant vector_view& view [[buffer(0)]],
    const device vector_shape* const shapes [[buffer(1)]],
    const device vector_placement* const placements [[buffer(2)]],
    device vector_totals& totals [[buffer(3)]],
    device vector_piece* const pieces [[buffer(4)]],
    const device vector_curve* const curves [[buffer(5)]],
    const device vector_contour* const contours [[buffer(6)]],
    const device vector_span* const spans [[buffer(7)]],
    const device vector_stroke* const strokes [[buffer(8)]],
    const device float* const dashes [[buffer(9)]],
    const device vector_span* const placed_spans [[buffer(11)]],
    constant uint& capacity [[buffer(12)]]) {
    const uint position = grid_index().x;
    const uint at = partition_point(0U, view.shape_count, [&](const uint index) { return placements[index].preceding_curves <= position; }) - 1U;
    const Placed_outline outline = Placed_outline::of(view, shapes[at], placements[at]);
    const uint index = shapes[at].first_curve + position - placements[at].preceding_curves;
    const auto listed = [&](const float2 range, const uint dash) {
        const uint slot = increment_count(totals.pieces, totals.most);
        slot < capacity ? void(pieces[slot] = {at, index, dash, range.x, range.y}) : void();
    };
    const auto stroked = [&] {
        const Outline_source source = Outline_source::of(curves, spans, placed_spans, shapes[at], placements[at]);
        const bool whole = stroke_pieces(source, strokes[shapes[at].stroke], dashes, contours[spans[index].contour], index, outline.projection, outline.region, listed);
        whole ? void() : exceed(totals.most);
    };
    metal::all(placements[at].outline.extent > 0U) ? (shapes[at].stroke != vector_none ? stroked() : listed(float2(0.0F), 0U)) : void();
}

[[kernel]] void vector_arcs(constant vector_view& view [[buffer(0)]],
    const device vector_shape* const shapes [[buffer(1)]],
    const device vector_placement* const placements [[buffer(2)]],
    device vector_totals& totals [[buffer(3)]],
    device vector_arc* const arcs [[buffer(4)]],
    const device vector_curve* const curves [[buffer(5)]],
    const device vector_contour* const contours [[buffer(6)]],
    const device vector_span* const spans [[buffer(7)]],
    const device vector_stroke* const strokes [[buffer(8)]],
    const device vector_piece* const pieces [[buffer(9)]],
    const device vector_width* const widths [[buffer(10)]],
    const device vector_span* const placed_spans [[buffer(11)]],
    constant uint& capacity [[buffer(12)]]) {
    const uint position = grid_index().x;
    const auto drawn = [&] {
        const vector_piece piece = pieces[position];
        const device vector_shape& shape = shapes[piece.shape];
        const Placed_outline outline = Placed_outline::of(view, shape, placements[piece.shape]);
        const float tolerance = metal::max(view.tolerance, 1.0F / float(vector_pixel_steps));
        const Outline_arc_writer sink{outline.region, arcs, totals, capacity, piece.shape};
        const auto filled = [&] {
            const vector_contour contour = contours[spans[piece.curve].contour];
            const Cubic_curve curve = cubic_curve(curves[piece.curve]);
            fill_outline(curve, outline.projection, outline.region, tolerance, sink);
            piece.curve + 1U == contour.first_curve + contour.curve_count ? emit_line(outline.projection.point(curve.end), outline.projection.point(float2(curves[contour.first_curve].start)), sink)
                                                                          : void();
        };
        const auto stroked = [&] {
            stroke_outline(Outline_source::of(curves, spans, placed_spans, shape, placements[piece.shape]), strokes[shape.stroke], widths, piece, outline.projection, outline.region, tolerance, sink);
        };
        shape.stroke != vector_none ? stroked() : filled();
    };
    position < totals.pieces ? drawn() : void();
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
