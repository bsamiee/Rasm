#include "graphics/materials/forming.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/kernel.h"
#include "joints.h"
#include "unit_finish.h"
#include "unit_list.h"
#include "units.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Listed_unit {
    float2 middle;
    float2 along;
    float2 size;
    uint element;
    uint kind;
    uint lot;
    int3 address;
    float projection;
    float depth;
    float piece_depth;
    float standing MEANING("Place within its batch from 0 to 1");
};

struct Unit_rows {
    device metal::atomic_uint* totals;
    device material_set_unit* units;
    device material_set_corner* corners;

    template <typename Corner>
    auto write(const constant material_unit_search& search, const packed_float3 stock, const Listed_unit unit, const uint count, const Corner corner) const -> void {
        const uint at = metal::atomic_fetch_add_explicit(&totals[0], 1U, metal::memory_order_relaxed);
        const uint first = metal::atomic_fetch_add_explicit(&totals[1], count, metal::memory_order_relaxed);
        const auto store = [&] {
            units[at] = material_set_unit{
                .middle = unit.middle,
                .along = unit.along,
                .size = unit.size,
                .first_corner = first,
                .corner_count = count,
                .element = unit.element,
                .piece = 0U,
                .kind = unit.kind,
                .lot = unit.lot,
                .region = search.region,
                .address = {unit.address.x, unit.address.y, unit.address.z},
                .projection = unit.projection,
                .depth = unit.depth,
                .piece_depth = unit.piece_depth,
                .standing = unit.standing - 0.5F,
                .stock = stock
            };
            each(Steps<material_cell_corners>(count), [&](const uint index) { corners[first + index] = corner(index); });
        };
        metal::all(uint2(at, first + count - 1U) < uint2(search.unit_capacity, search.corner_capacity)) ? store() : void();
    }

    auto write(const constant material_unit_search& search, const packed_float3 stock, const Listed_unit unit, const float4 piece, const float4 whole, const uint4 joints) const -> void {
        const bool4 sawn(piece.xy > whole.xy, piece.zw < whole.zw);
        write(search, stock, unit, 4U, [&](const uint index) {
            const bool2 beyond(index == 1U || index == 2U, index > 1U);
            const uint4 sides(1U, 2U, 3U, 0U);
            return material_set_corner{metal::select(piece.xy, piece.zw, beyond), 0.0F, 0U, uchar(sawn[sides[index]]), uchar(metal::min(joints[sides[index]], 255U))};
        });
    }
};

struct Search_frame {
    int2 lanes;
    float2 cell;
    float2 low;
    int2 square;

    static auto of(const constant material_unit_search& search, const uint2 square) -> Search_frame {
        return {int2(int(search.across), int(search.up)), float2(search.cell), float2(search.low[search.across], search.low[search.up]), int2(square)};
    }

    auto holds(const float2 middle) const -> bool { return metal::all(int2(metal::floor((middle - low) / cell)) == square); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto stands_in(const float4 whole, const float4 piece) -> float2 { return metal::clamp(0.5F * (whole.xy + whole.zw), piece.xy, piece.zw); }

[[gnu::always_inline]] static inline auto bond_listed(const material_units laid,
    const material_unit_object wall,
    const uint object,
    const Pattern_period period,
    const constant material_unit_search& search,
    const Search_frame frame,
    const Unit_rows rows) -> void {
    const Set_out_wall set = laid.set_out(wall, laid.bond.module(laid.sides(), laid.joints, period));
    const float3 start(laid.start(wall), 0.0F);
    const auto seen = [&](const float3 held) { return float2(held[frame.lanes.x], held[frame.lanes.y]); };
    const auto cornered = [&](const float2 squares) {
        float3 place = float3(search.low) - start;
        place[frame.lanes.x] += squares.x * frame.cell.x;
        place[frame.lanes.y] += squares.y * frame.cell.y;
        return place;
    };
    const auto visited = [&](const uint held, const Unit_place unit) __attribute__((always_inline)) {
        const auto boxed = [&](const Unit_box box) { return float4(seen(float3(box.low) + start), seen(float3(box.high) + start)); };
        const float4 piece = boxed(unit.piece);
        const float4 whole = boxed(unit.whole);
        const bool solid = metal::all(piece.zw > piece.xy) && metal::all(metal::isfinite(whole.zw - whole.xy)) && row_at(laid.bond.kinds, unit.kind).vacancy == material_vacancy_none;
        const auto listed = [&] {
            const uint inward = 3U - search.across - search.up;
            const float2 face = whole.zw - whole.xy;
            const bool level = face.x >= face.y;
            const Unit_draw drawn = laid.drawn(unit, set.choices, object, 0U);
            rows.write(search,
                laid.sides(unit.size),
                {0.5F * (whole.xy + whole.zw),
                    level ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F),
                    level ? face : face.yx,
                    drawn.element,
                    row_at(laid.bond.kinds, unit.kind).name,
                    drawn.lot,
                    int3(unit.address),
                    unit.projection,
                    unit.whole.high[inward] - unit.whole.low[inward],
                    unit.piece.high[inward] - unit.piece.low[inward],
                    drawn.standing},
                piece,
                whole,
                uint4(unit.low_joints[frame.lanes.x], unit.low_joints[frame.lanes.y], unit.high_joints[frame.lanes.x], unit.high_joints[frame.lanes.y]));
        };
        return (solid && frame.holds(stands_in(whole, piece)) ? listed() : void(), held + 1U);
    };
    set.swept(cornered(float2(frame.square)), cornered(float2(frame.square) + 1.0F), frame.lanes, 0U, visited);
}

[[gnu::always_inline]] static inline auto cell_listed(const material_units laid,
    const material_unit_object wall,
    const uint object,
    const Pattern_period period,
    const constant material_unit_search& search,
    const Search_frame frame,
    const Unit_rows rows) -> void {
    struct Walk {
        uint part;
        uint first;
    };

    const float2 start = laid.start(wall);
    const Unit_module grid = laid.module(period);
    const float2 middle = grid.tile.stated * (frame.low + (float2(frame.square) + 0.5F) * frame.cell - start);
    const float margin = 0.5F * metal::max(frame.cell.x, frame.cell.y) * metal::max(metal::length(grid.tile.stated[0]), metal::length(grid.tile.stated[1]));
    const Unit_layout<Unit_distortion> layout{laid, grid, {float3(middle, 0.0F), float3(0.0F), float3(0.0F)}, margin, {}, {}, object, 0U, start};
    const float2 scale(metal::length(grid.tile.laid[0]), metal::length(grid.tile.laid[1]));
    const auto set = [&](const float2 place) { return start + grid.tile.laid * place; };

    const auto entered = [&](const uint, const Walk held) {
        const auto part = layout.part_at(held.part, held.first);
        const float4 box =
            fold(Steps<material_cell_corners>(part.count), float4(INFINITY, INFINITY, -INFINITY, -INFINITY), [&](const uint index, const float4 found) { return layout.bounds(part, index, found); });
        const auto unit = layout.enclosed(part, box);
        const auto placed = [&](const float2 moved) {
            const auto place = layout.place_unit(part, unit, moved, -INFINITY);
            const uint key = layout.named(place.name);
            const Unit_identity own = layout.identified(key, place.kind, place.middle);
            const float2 center = set(place.middle);
            const auto rectangle = [&] {
                const float2 half_extent = place.half_extent - 0.5F * float2(laid.joint);
                const auto corner = [&](const uint index) {
                    const float2 side(index == 1U || index == 2U ? 1.0F : -1.0F, index > 1U ? 1.0F : -1.0F);
                    return material_set_corner{set(place.middle + side * half_extent), 0.0F, 0U, 0U, 0U};
                };

                const bool level = place.axis.x > 0.0F;
                const auto listed = [&] {
                    rows.write(search,
                        float3(0.0F),
                        {center,
                            place.axis,
                            2.0F * (level ? half_extent * scale : (half_extent * scale).yx),
                            own.element,
                            own.kind,
                            own.lot,
                            int3(int2(metal::floor(place.middle / layout.grid.pitch)), 0),
                            place.rise,
                            laid.sides().z,
                            laid.sides().z,
                            own.standing},
                        4U,
                        corner);
                };
                metal::all(half_extent > 0.0F) && frame.holds(center) ? listed() : void();
            };
            const auto outlined = [&] {
                const auto corner = [&](const uint index) {
                    const uint next = index % part.count;
                    return float3(layout.departed(layout.corner(part, next) + moved), laid.cell.corners[part.first + next].bulge);
                };
                const auto inset = [&](const uint index) {
                    const float3 before = corner(index + part.count - 1U);
                    const float3 own_corner = corner(index);
                    const float3 after = corner(index + 1U);
                    const auto nearer = [&](const uint, const float2 held_point) {
                        const Outline_side in = outline_side(before, own_corner.xy, held_point, 0U);
                        const Outline_side out = outline_side(own_corner, after.xy, held_point, 0U);
                        const auto left = [&](const Outline_side side) { return side.level + 0.5F * metal::length(side.normal * float2(laid.joint)); };
                        const float area = wedge(in.normal, out.normal);
                        const float2 step = (left(in) * float2(out.normal.y, -out.normal.x) - left(out) * float2(in.normal.y, -in.normal.x)) * safe_div(1.0F, area);
                        return held_point - (metal::abs(area) > 0x1p-10F ? step : 0.5F * (left(in) * in.normal + left(out) * out.normal));
                    };
                    return fold(Steps<4U>(), own_corner.xy, nearer);
                };
                const auto finished = [&](const uint index) {
                    const float2 from = inset(index);
                    const float bulge = corner(index).z;
                    const auto bent = [&] {
                        const float2 to = inset((index + 1U) % part.count);
                        const float radius = 1.0F / metal::abs(outline_side(corner(index), corner(index + 1U).xy, from, 0U).bend);
                        const float half_turn = metal::asin(metal::min(0.5F * metal::length(to - from) / radius, 1.0F));
                        const float turned = metal::abs(bulge) > 1.0F ? M_PI_F - half_turn : half_turn;
                        return metal::copysign(metal::tan(0.5F * turned), bulge);
                    };
                    return material_set_corner{set(from), bulge != 0.0F ? bent() : 0.0F, 0U, 0U, 0U};
                };
                const auto listed = [&] {
                    rows.write(search,
                        float3(0.0F),
                        {center,
                            place.axis,
                            layout.spanned(metal::transpose(rotation(place.axis)), (2.0F * place.half_extent - float2(laid.joint)) * scale),
                            own.element,
                            own.kind,
                            own.lot,
                            int3(int2(metal::floor(place.middle / layout.grid.pitch)), 0),
                            place.rise,
                            laid.sides().z,
                            laid.sides().z,
                            own.standing},
                        part.count,
                        finished);
                };
                frame.holds(center) ? listed() : void();
            };
            part.count == 2U ? rectangle() : outlined();
        };
        each(Steps<material_unit_window>(unit.rows.count), [&](const uint line) {
            const auto row = layout.course(part, unit, line);
            each(Steps<material_unit_window>(row.count), [&](const uint column) { placed(float(row.first + int(column)) * part.step[0] + row.from); });
        });
        return Walk{held.part + 1U, part.end()};
    };
    fold(Steps<material_cell_units>(), Walk{0U, 0U}, entered, [](const Walk held) { return held.first < material_cell_corners; });
}

[[gnu::always_inline]] static inline auto listing_of(const material_units laid, const material_unit_object wall) -> material_unit_listing {
    const bool2 ended = float3(wall.high).xy > float3(wall.low).xy;

    return !metal::all(laid.size > 0.0F)                                       ? material_unit_listing_undivided
           : laid.angle != 0.0F                                                ? material_unit_listing_turned
           : laid.arch.span > 0.0F && laid.arch.rise > 0.0F                    ? material_unit_listing_arched
           : !laid.bonded() && laid.tessellation != material_tessellation_cell ? material_unit_listing_drawn
           : wall.edges.count > 0U || (!laid.bonded() && metal::any(ended))    ? material_unit_listing_loose
                                                                               : material_unit_listing_whole;
}

[[gnu::always_inline]] static inline auto repeat_of(const material_units laid) -> float2 {
    constexpr float near = 0x1p-10F;
    constexpr uint most = 64U;
    const auto whole = [](const float turns) { return metal::abs(turns - metal::rint(turns)) < near; };
    const auto times = [&](const float share) {
        return float(fold(Steps<most>(), 1U, [](const uint, const uint held) { return held + 1U; }, [&](const uint held) { return !whole(float(held) * share); }));
    };
    const auto patterns = laid.spacings();
    const auto shared = [&](const uint index, const float held) {
        const float along = patterns[index].along.x;
        return along > 0.0F ? held * times(held / along) : held;
    };
    const float2 up(patterns[0].up.x, patterns[0].up.y);
    const float across = fold(Steps<material_stated_steps_limit>(), metal::abs(patterns[0].along.x), shared);
    const bool level = patterns[0].along.y == 0.0F && across > 0.0F && up.y > 0.0F;
    const float2 repeat = level ? float2(across, up.y * times(up.x / across)) : float2(0.0F);
    const float2 stated = laid.bonded() ? float2(patterns[0].along.x, up.y) : repeat;
    return metal::select(float2(0.0F), stated, stated < float(most) * laid.pitch());
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_units, &material_units::bond, &material_units::arch, &material_units::crown);
MATERIAL_SPACINGS(material_units);
MATERIAL_STAGE(material_pointing);
MATERIAL_STAGE(material_joint_filler);
MATERIAL_STAGE(material_bevel);
MATERIAL_STAGE(material_shade_variation);

[[kernel, host_name("material_units_units_measured")]] void units_measured(
    const device material_units& stated [[buffer(0)]], constant material_unit_site& site [[buffer(1)]], device material_unit_measure& measure [[buffer(2)]]) {
    const material_units laid = stated;
    const material_unit_object wall = laid.owner(site.object);
    const bool3 ended = float3(wall.high) > float3(wall.low);
    const auto longer = [&](const uint index, const float held) {
        return metal::max(held, metal::max3(laid.bond.sizes.first[index].size[0], laid.bond.sizes.first[index].size[1], laid.bond.sizes.first[index].size[2]));
    };
    const float side = fold(Steps<field_rows_limit>(laid.bond.sizes.count), metal::max3(laid.sides().x, laid.sides().y, laid.sides().z), longer);
    const auto reached = [&](const uint index, const float2 held) {
        const float4 reach = metal::abs(float4(laid.cell.corners[index].reach));
        return metal::max(held, float2(metal::dot(reach.xy, laid.pitch()), metal::dot(reach.zw, laid.pitch())));
    };
    const float2 cell = fold(Steps<material_cell_corners>(), float2(side), reached);
    const float3 largest = laid.bonded() ? float3(side) : float3(2.0F * metal::max(cell.x, cell.y));
    const auto wider = [&](const uint index, const float held) { return metal::max3(held, laid.joints.first[index].width, laid.joints.first[index].most); };
    const float plain = metal::max(laid.joint.x, laid.joint.y) * (1.0F + site.stretch);
    const float widest = laid.bonded() ? fold(Steps<field_rows_limit>(laid.joints.count), 0.0F, wider) : plain;
    measure = material_unit_measure{
        listing_of(laid, wall),
        float3(laid.pitch(), laid.sides().z),
        largest,
        metal::select(float3(-INFINITY, -INFINITY, 0.0F), float3(wall.low), ended),
        metal::select(float3(INFINITY), float3(wall.high), ended),
        metal::select(repeat_of(laid), float2(site.tile), float2(site.tile) > 0.0F),
        widest
    };
}

[[kernel, host_name("material_units_units_listed")]] void units_listed(const device material_units& stated [[buffer(0)]],
    constant material_unit_site& site [[buffer(1)]],
    constant material_unit_search& search [[buffer(2)]],
    device metal::atomic_uint* totals [[buffer(3)]],
    device material_set_unit* units [[buffer(4)]],
    device material_set_corner* corners [[buffer(5)]]) {
    const material_units laid = stated;
    const material_unit_object wall = laid.owner(site.object);
    const Pattern_period period(float2(site.tile), site.stretch);
    const Search_frame frame = Search_frame::of(search, grid_position());
    const Unit_rows rows{totals, units, corners};
    const uint drawer = laid.named(site.object, 0U);
    laid.bonded() ? bond_listed(laid, wall, drawer, period, search, frame, rows) : cell_listed(laid, wall, drawer, period, search, frame, rows);
}
