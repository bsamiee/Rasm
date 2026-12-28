#include <metal_stdlib>

#include "drawings.h"
#include "drawings.hpp"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/bezier.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "paths.h"
#include "strokes.h"
#include "tiles.hpp"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto exceed(device uint& maximum) -> void { metal::atomic_store_explicit(reinterpret_cast<device metal::atomic_uint*>(&maximum), uint(vector_none), metal::memory_order_relaxed); }

static inline auto increment_count(device uint& total, device uint& maximum) -> uint {
    const uint slot = metal::atomic_fetch_add_explicit(reinterpret_cast<device metal::atomic_uint*>(&total), 1U, metal::memory_order_relaxed);
    slot == vector_none - 1U ? exceed(maximum) : void();
    return slot;
}

// --- [TYPES] ---------------------------------------------------------------------------

struct Placed_outline {
    Projection projection;
    Region region;

    static auto of(const device vector_placed& placed) -> Placed_outline {
        constexpr float side = float(vector_tile_side);
        const float2 low = float2(placed.tiles.first) * side;
        return {{transform(placed.matrix)}, {low, low + float2(placed.tiles.extent) * side}};
    }
};

struct Outline_rows {
    Drawing_block drawing;
    const device vector_span* view_spans;

    auto curves() const -> const device vector_curve* { return drawing.rows<vector_curve>(drawing.header().curves); }

    auto contour_of(const uint curve) const -> vector_contour {
        const device vector_block& block = drawing.header();
        return drawing.rows<vector_contour>(block.contours)[drawing.rows<vector_span>(block.spans)[curve].contour];
    }

    auto source(const device vector_placed& placed, const uint first_curve) const -> Outline_source {
        const device vector_span* const own = drawing.rows<vector_span>(drawing.header().spans) + first_curve;
        return {curves(), placed.first_span == vector_none ? own : view_spans + placed.first_span, first_curve, placed.unit};
    }
};

struct Outline_arc_writer {
    Region region;
    device vector_arc* arcs;
    device vector_totals& totals;
    uint capacity;
    uint placed;

    [[gnu::noinline]] auto operator()(const Quadratic_arc traced) const -> void {
        const float2 start = snap_to_subpixel_grid(traced.start);
        const float2 end = snap_to_subpixel_grid(traced.end);
        const float2 low = metal::min3(start, traced.control, end);
        const float2 high = metal::max3(start, traced.control, end);
        const float2 control = high.x < region.low.x ? 0.5F * (start + end) : traced.control;
        const auto stored = [&] {
            const uint slot = increment_count(totals.found.arcs, totals.most);
            slot < capacity ? void(arcs[slot] = {packed_float2(start), packed_float2(control), packed_float2(end), placed}) : void();
        };
        metal::any(low != high) && metal::all(low <= region.high) && high.y >= region.low.y ? stored() : void();
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void vector_pieces(const device uchar* const drawing [[buffer(0)]],
    const device vector_placed* const placed [[buffer(1)]],
    device vector_piece* const pieces [[buffer(2)]],
    device vector_totals& totals [[buffer(3)]],
    constant vector_window& window [[buffer(4)]],
    const device vector_span* const view_spans [[buffer(5)]]) {
    const uint position = grid_index().x;
    const Outline_rows rows{{drawing}, view_spans};
    const auto listed = [&](const uint at, const uint curve, const float2 range, const uint dash) {
        const uint slot = increment_count(totals.found.pieces, totals.most);
        slot < window.room.pieces ? void(pieces[slot] = {at, curve, dash, range.x, range.y}) : void();
    };
    const auto divided = [&] {
        const uint count = metal::min(totals.found.placed, window.room.placed);
        const uint at = partition_point(0U, count, [&](const uint index) { return placed[index].preceding_curves <= position; }) - 1U;
        const device vector_placed& shape = placed[at];
        const device vector_item& item = rows.drawing.items()[shape.item];
        const uint curve = item.first_curve + position - shape.preceding_curves;
        const auto stroked = [&] {
            const Placed_outline outline = Placed_outline::of(shape);
            const device float* const dashes = rows.drawing.rows<float>(rows.drawing.header().dashes);
            const bool whole = stroke_pieces(rows.source(shape, item.first_curve),
                rows.drawing.strokes()[item.stroke],
                dashes,
                rows.contour_of(curve),
                curve,
                outline.projection,
                outline.region,
                [&](const float2 range, const uint dash) { listed(at, curve, range, dash); });
            whole ? void() : exceed(totals.most);
        };
        shape.tiles.extent.x > 0U && curve - item.first_curve < item.curve_count ? (item.stroke != vector_none ? stroked() : listed(at, curve, float2(0.0F), 0U)) : void();
    };
    (position < totals.found.curves && window.room.placed > 0U) ? divided() : void();
}

[[kernel]] void vector_arcs(const device uchar* const drawing [[buffer(0)]],
    const device vector_placed* const placed [[buffer(1)]],
    const device vector_piece* const pieces [[buffer(2)]],
    device vector_arc* const arcs [[buffer(3)]],
    device vector_totals& totals [[buffer(4)]],
    constant vector_window& window [[buffer(5)]],
    const device vector_span* const view_spans [[buffer(6)]]) {
    const uint position = grid_index().x;
    const Outline_rows rows{{drawing}, view_spans};
    const auto drawn = [&] {
        const vector_piece piece = pieces[position];
        const device vector_placed& shape = placed[piece.placed];
        const device vector_item& item = rows.drawing.items()[shape.item];
        const device vector_curve* const curves = rows.curves();
        const Placed_outline outline = Placed_outline::of(shape);
        const float flatness = metal::max(window.flatness, 1.0F / float(vector_pixel_steps));
        const Outline_arc_writer sink{outline.region, arcs, totals, window.room.arcs, piece.placed};
        const auto filled = [&] {
            const vector_contour contour = rows.contour_of(piece.curve);
            const Cubic_curve curve = cubic_curve(curves[piece.curve]);
            fill_outline(curve, outline.projection, outline.region, flatness, sink);
            piece.curve + 1U == contour.first_curve + contour.curve_count ? emit_line(outline.projection.point(curve.end), outline.projection.point(float2(curves[contour.first_curve].start)), sink)
                                                                          : void();
        };
        const auto stroked = [&] {
            const device vector_width* const widths = rows.drawing.rows<vector_width>(rows.drawing.header().widths);
            stroke_outline(rows.source(shape, item.first_curve), rows.drawing.strokes()[item.stroke], widths, piece, shape.seed, outline.projection, outline.region, flatness, sink);
        };
        item.stroke != vector_none ? stroked() : filled();
    };
    position < metal::min(totals.found.pieces, window.room.pieces) ? drawn() : void();
}
