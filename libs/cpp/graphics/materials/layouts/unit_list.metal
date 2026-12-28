#include "graphics/shading/instantiation.h"
#include "graphics/shading/kernel.h"
#include "layout.h"
#include "unit_list.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Listed_piece {
    Unit_place unit;
    float2 low;
    float2 high;
    float2 from;
    float2 to;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Laying, typename Write>
[[gnu::always_inline]] static inline auto listed(const Laying layout, const Set_out_wall wall, const constant material_unit_search& search, const uint2 square, const Write write) -> void {
    const int2 lanes(int(search.across), int(search.up));
    const float2 cell(search.cell);
    const float3 corner(search.low);
    const auto seen = [&](const float3 held) { return float2(held[lanes.x], held[lanes.y]); };
    const auto probed = [&](const uint index, const uint4 held) {
        const float2 offset = float2(square + uint2(index & 1U, index >> 1U)) * cell;
        const float3 place = corner + metal::select(float3(0.0F), float3(offset.x), int3(0, 1, 2) == lanes.x) + metal::select(float3(0.0F), float3(offset.y), int3(0, 1, 2) == lanes.y);
        const Unit_place unit = wall.at(layout, place);
        const uint key = metal::max(unit.key, 1U);
        const Listed_piece piece{unit, seen(float3(unit.piece.low)), seen(float3(unit.piece.high)), seen(float3(unit.whole.low)), seen(float3(unit.whole.high))};
        const float2 middle = metal::clamp(0.5F * (piece.from + piece.to), piece.low, piece.high);
        const bool owned = metal::all(int2(metal::floor((middle - seen(corner)) / cell)) == int2(square));
        const bool solid = metal::all(piece.high > piece.low) && metal::all(metal::isfinite(piece.to - piece.from));
        const bool vacant = unit.kind - 1U < layout.bond.kinds.count && layout.bond.kinds.first[unit.kind - 1U].vacant != 0U;
        const bool fresh = metal::all(held != key) && owned && solid && !vacant;
        return (fresh ? write(piece) : void(), metal::select(held, uint4(key), uint4(0U, 1U, 2U, 3U) == index));
    };
    fold(Steps<4U>(), uint4(0U), probed);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Laying>
[[kernel]] void units_measured(const device Laying& stated [[buffer(0)]], constant uint& object [[buffer(1)]], device material_unit_measure& measure [[buffer(2)]]) {
    const Laying layout = stated;
    const Set_out_wall wall = layout.wall(object, Pattern_period());
    measure = material_unit_measure{layout.bond.smallest(wall.module), float3(wall.edges.low) + wall.line, float3(wall.edges.high) + wall.line};
}

template <typename Laying>
[[kernel]] void units_listed(const device Laying& stated [[buffer(0)]],
    constant uint& object [[buffer(1)]],
    constant material_unit_search& search [[buffer(2)]],
    device metal::atomic_uint* totals [[buffer(3)]],
    device material_set_unit* units [[buffer(4)]],
    device material_set_corner* corners [[buffer(5)]]) {
    const Laying layout = stated;
    const Set_out_wall wall = layout.wall(object, Pattern_period());
    const auto written = [&](const Listed_piece piece) {
        const uint at = metal::atomic_fetch_add_explicit(&totals[0], 1U, metal::memory_order_relaxed);
        const uint first = metal::atomic_fetch_add_explicit(&totals[1], 4U, metal::memory_order_relaxed);
        const float2 face = piece.to - piece.from;
        const bool level = face.x >= face.y;
        const uint inward = 3U - search.across - search.up;
        const float3 whole = float3(piece.unit.whole.high) - float3(piece.unit.whole.low);
        const float3 left = float3(piece.unit.piece.high) - float3(piece.unit.piece.low);
        const uint kind = piece.unit.kind;
        const Unit_draw drawn = layout.drawn(piece.unit, wall.object.choices, object);
        const auto store = [&] {
            units[at] = material_set_unit{
                .middle = 0.5F * (piece.from + piece.to),
                .along = level ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F),
                .size = level ? face : face.yx,
                .first_corner = first,
                .corner_count = 4U,
                .element = drawn.element,
                .piece = 0U,
                .kind = kind,
                .lot = drawn.lot,
                .region = search.region,
                .address = {piece.unit.address[0], piece.unit.address[1], piece.unit.address[2]},
                .projection = kind - 1U < layout.bond.kinds.count ? layout.bond.kinds.first[kind - 1U].projection : 0.0F,
                .depth = whole[inward],
                .piece_depth = left[inward],
                .stock = layout.size
            };
            const bool2 before = piece.low > piece.from;
            const bool2 after = piece.high < piece.to;
            corners[first] = material_set_corner{piece.low, 0.0F, 0U, ushort(before.y)};
            corners[first + 1U] = material_set_corner{float2(piece.high.x, piece.low.y), 0.0F, 0U, ushort(after.x)};
            corners[first + 2U] = material_set_corner{piece.high, 0.0F, 0U, ushort(after.y)};
            corners[first + 3U] = material_set_corner{float2(piece.low.x, piece.high.y), 0.0F, 0U, ushort(before.x)};
        };
        metal::all(uint2(at, first + 3U) < uint2(search.unit_capacity, search.corner_capacity)) ? store() : void();
    };
    listed(layout, wall, search, grid_position(), written);
}

INSTANTIATE_KERNEL("material_layout_units_measured", units_measured, material_layout);
INSTANTIATE_KERNEL("material_layout_units_listed", units_listed, material_layout);
