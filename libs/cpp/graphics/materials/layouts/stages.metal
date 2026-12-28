#include "graphics/materials/ceramics/fired_clay.h"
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
    uint zone MEANING("Zone it was laid in, counted from 1, 0 for the wall");
    float4 splay MEANING("Outward shift of left, right, foot and head in the axes of the unit") = 0.0F;
    float inset = 0.0F;
    float2 covered = 0.0F;
};

static inline auto following_corner(const uint index, const uint count, const uint own = 0U, const bool limits = false) -> uint {
    const bool trimming = index >= own;
    const uint first = trimming ? own + (limits ? (index - own) / 4U * 4U : 0U) : 0U;
    const uint end = trimming ? (limits ? first + 4U : count) : own;
    return index + 1U < end ? index + 1U : first;
}

struct Zone_limits {
    material_zone_limit_rows rows{};
    float2 place = 0.0F;
    float reach = 0.0F;

    auto corner(const uint index) const -> float3 {
        const material_zone_limit limit = rows.first[index / 4U];
        const float2 normal = safe_normalize(float2(limit.normal));
        const float2 tangent(-normal.y, normal.x);
        const float length = reach + metal::length(float2(limit.point));
        const uint side = index % 4U;
        const float2 offset = (side < 2U ? -tangent : tangent) - float(side == 0U || side == 3U) * normal;
        return float3(place + float2(limit.point) + length * offset, 0.0F);
    }
};

MEANING("Line the units around a zone are cut to, clockwise as an opening is: the back of its rings, then the jambs or the soffit") struct Zone_line {
    Zone_rings rings;
    float gap MEANING("Half the joint the units keep from it");

    auto count() const -> uint {
        const uint sides = rings.zone.sides();
        return 2U * sides + (rings.zone.closed != 0U ? 0U : rings.zone.jamb > 0.0F ? 4U : sides + 1U);
    }

    auto corner(const uint index) const -> float3 {
        const auto& zone = rings.zone;
        const uint sides = zone.sides();
        const bool open = zone.closed == 0U;
        const auto back = [&](const uint next) {
            const uint side = next / 2U;
            const float share = float(next % 2U);
            const float length = zone.side_length(side);
            const float past = open && next == 0U ? -gap : open && next + 1U == 2U * sides ? gap : 0.0F;
            const float before = fold(Steps<field_rows_limit>(side), 0.0F, [&](const uint passed, const float held) { return held + zone.side_length(passed); });
            const float slant = metal::length(zone.bedded(zone.along_side(side, share)).outward);
            const Curve_station at = zone.along_side(side, share + safe_div(past * slant, length));
            const float2 outward = zone.along_side(following_corner(side, sides), 0.0F).outward;
            const float kink = metal::precise::atan2(wedge(at.outward, outward), metal::dot(at.outward, outward));
            const bool ends = open && side + 1U == sides;
            const float bulge = next % 2U == 0U ? zone.corner(side).z : ends ? 0.0F : metal::tan(0.25F * kink);
            return float3(at.place + zone.bedded(at).outward * (rings.built(zone.rings.count, before + share * length) + gap), bulge);
        };
        const auto jambs = [&](const uint next) {
            const float2 side(next < 2U ? 1.0F : -1.0F, next == 1U || next == 2U ? 1.0F : 0.0F);
            return float3(float2(zone.place) + rotation(zone.turn) * float2(side.x * (0.5F * zone.span + gap), -side.y * (zone.jamb + gap)), 0.0F);
        };
        const auto soffit = [&](const uint next) {
            const uint side = next < sides ? sides - 1U - next : 0U;
            const Curve_station at = zone.along_side(side, float(next < sides));
            return float3(at.place - at.outward * gap, next < sides ? -zone.corner(side).z : 0.0F);
        };
        return index < 2U * sides ? back(index) : zone.jamb > 0.0F ? jambs(index - 2U * sides) : soffit(index - 2U * sides);
    }
};

static inline auto side_steps(const material_set_corner from, const material_set_corner to, const float step) -> uint {
    const float length = curve_side_length(float2(to.place) - float2(from.place), from.bulge);
    return uint(metal::clamp(metal::ceil(length / step), 1.0F, float(field_rows_limit)));
}

struct Unit_rows {
    device metal::atomic_uint* totals;
    device material_set_unit* units;
    device material_set_corner* corners;
    device material_unit_seat* seats;
    const material_units& layout;
    uint instance;

    template <typename Corner>
    auto write(const constant material_unit_search& search, const packed_float3 stock, const Listed_unit& unit, const material_unit_seat seat, const uint count, const Corner corner) const -> void {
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
                .splay = unit.splay,
                .stock = stock,
                .zone = unit.zone,
                .inset = unit.inset,
                .covered = unit.covered
            };
            each(Steps<field_rows_limit>(count), [&](const uint index) { corners[first + index] = corner(index); });
            const auto seated = [&] {
                const material_tolerance by = layout.worked<&material_unit_work::tolerance, &material_units::tolerance>(unit.kind);
                const float wander = by.wander > 0.0F && layout.tolerance.reach > 0.0F && unit.address.z != material_leaf_line ? layout.tolerance.reach : INFINITY;
                const float course = layout.tolerance.drift * layout.tolerance.span > 0.0F ? layout.tolerance.span : INFINITY;
                const float step = metal::max(finest_relief, 0.125F * metal::min(wander, course));
                const auto measured = [&](const uint index, const uint held) {
                    return held
                           + side_steps(corners[first + index],
                               corners[first + following_corner(index, count, seat.own, unit.address.z == material_leaf_line || unit.address.z == material_leaf_voussoir)],
                               step);
                };
                const uint points = metal::isfinite(step) ? fold(Steps<field_rows_limit>(count), 0U, measured) : count;
                const uint start = metal::atomic_fetch_add_explicit(&totals[2], points, metal::memory_order_relaxed);
                seats[at] = with<&material_unit_seat::first, &material_unit_seat::step>(seat, start, step);
            };
            search.state == material_unit_state_laid ? seated() : void();
        };
        metal::all(uint2(at, first + count - 1U) < uint2(search.unit_capacity, search.corner_capacity)) ? store() : void();
    }

    MEANING("Writes a unit by its corners, those past its own the line that trims it, each side of its own facing one joint") template <typename Corner>
    [[gnu::always_inline]] auto outlined(const constant material_unit_search& search,
        const material_unit_seat seat,
        const Unit_draw drawn,
        const Unit_place& place,
        const Unit_frame frame,
        const uint joint,
        const uint own,
        const uint count,
        const Corner corner,
        const Zone_limits limits = {}) const -> void {
        const float depth = layout.sides().z;
        const Listed_unit unit{
            frame.middle, frame.axis, 2.0F * frame.half_extent, drawn.element, frame.kind, drawn.lot, int3(place.address), place.projection, depth, depth, drawn.standing, place.zone
        };
        write(search, float3(0.0F), unit, seat, count + 4U * limits.rows.count, [&](const uint index) {
            const float3 found = index < count ? corner(index) : limits.corner(index - count);
            const uint ring = index < count ? 0U : (index - count) / 4U;
            return material_set_corner{found.xy, found.z, ushort(index < own ? 0U : uint(material_corner_trimming) + ring), 0U, uchar(index < own ? metal::min(joint, 255U) : 0U)};
        });
    }

    template <typename Placed, typename Rim>
    auto write(const constant material_unit_search& search,
        const packed_float3 stock,
        const Listed_unit& unit,
        const material_unit_seat seat,
        const float4 piece,
        const float4 whole,
        const uint4 joints,
        const Placed placed,
        const uint count,
        const Rim rim) const -> void {
        const bool4 sawn(piece.xy > whole.xy, piece.zw < whole.zw);
        const bool mirrored = wedge(float2(seat.along), float2(seat.up)) < 0.0F;
        write(search, stock, unit, seat, 4U + count, [&](const uint index) {
            const uint point = mirrored ? 3U - index : index;
            const bool2 beyond(point == 1U || point == 2U, point > 1U);
            const uint side = (point + uint(!mirrored)) % 4U;
            const auto trim = [&] {
                const float3 corner = rim(index - 4U);
                return material_set_corner{corner.xy, corner.z, material_corner_trimming, 0U, 0U};
            };
            return index >= 4U ? trim() : material_set_corner{placed(metal::select(piece.xy, piece.zw, beyond)), 0.0F, 0U, uchar(sawn[side]), uchar(metal::min(joints[side], 255U))};
        });
    }
};

struct Search_frame {
    int2 lanes;
    float2 cell;
    float2 low;
    int2 square;

    static auto of(const constant material_unit_search& search, const uint2 number) -> Search_frame {
        return {int2(int(search.across), int(search.up)), float2(search.cell), float2(search.low[search.across], search.low[search.up]), int2(number)};
    }

    auto holds(const float2 middle) const -> bool { return metal::all(int2(metal::floor((middle - low) / cell)) == square); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Place within a piece nearest the middle of its whole unit, short of the high sides, which belong to the square beyond") static inline auto stands_in(const float4 whole, const float4 piece)
    -> float2 {
    constexpr float inward = 0x1p-13F;
    return metal::clamp(0.5F * (whole.xy + whole.zw), piece.xy, metal::max(piece.xy, piece.zw - inward));
}

template <typename Rim>
static inline auto bond_listed(const material_units& laid,
    const material_unit_object& wall,
    const uint object,
    const Laid_panel& part,
    const uint count,
    const Rim rim,
    const constant material_unit_search& search,
    const Search_frame frame,
    const Unit_rows rows) -> void {
    const float2 middle = frame.low + (float2(frame.square) + 0.5F) * frame.cell;
    const float2 first = laid.start(wall);
    const Unit_module grid = part.grid;
    const Set_out_wall set = laid.set_out(part);
    const bool turned = laid.angle != 0.0F || part.zone != 0U;
    const bool mirrored = wedge(grid.tile.laid[0], grid.tile.laid[1]) < 0.0F;
    const float3 start(first + part.place, 0.0F);
    const float3 from = turned ? float3(0.0F) : start;
    const auto placed = [&](const float2 place) { return turned ? start.xy + grid.tile.laid * Laid_panel::plan(place, part.vault) : place; };
    const auto seen = [&](const float3 held) { return float2(held[frame.lanes.x], held[frame.lanes.y]); };
    const auto cornered = [&](const float2 squares) {
        float3 place = float3(search.low) - start;
        place[frame.lanes.x] += squares.x * frame.cell.x;
        place[frame.lanes.y] += squares.y * frame.cell.y;
        return place;
    };
    const auto visited = [&](const uint held, const Unit_place& unit) {
        const auto boxed = [&](const Unit_box box) { return float4(seen(float3(box.low) + from), seen(float3(box.high) + from)); };
        const float4 piece = boxed(unit.piece);
        const float4 whole = boxed(unit.whole);
        const bool solid = metal::all(piece.zw > piece.xy) && metal::all(metal::isfinite(whole.zw - whole.xy)) && row_at(laid.bond.kinds, unit.kind).vacancy == material_vacancy_none;
        const auto listed = [&] {
            const uint inward = 3U - search.across - search.up;
            const float2 face = whole.zw - whole.xy;
            const bool level = face.x >= face.y;
            const bool homes = turned && metal::any(grid.tile.period > 0.0F);
            const float2 center = 0.5F * (whole.xy + whole.zw);
            const Unit_place home = homes ? with<&Unit_place::address>(unit, set.at(float3(grid.tile.homed(center), 0.0F)).address) : unit;
            const Unit_draw drawn = laid.drawn(home, wall, object, rows.instance, grid, placed(center));
            const float2 along = level ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F);
            const float4 splay = level ? unit.splay : unit.splay.zwyx;
            rows.write(
                search,
                unit.covered > 0.0F ? float3(face.x, face.y + unit.covered, laid.sides(unit.size).z) : laid.sides(unit.size),
                {placed(center),
                    turned ? safe_normalize(grid.tile.laid * along) : along,
                    level ? face : face.yx,
                    drawn.element,
                    row_at(laid.bond.kinds, unit.kind).name,
                    drawn.lot,
                    int3(home.address),
                    unit.projection,
                    unit.whole.high[inward] - unit.whole.low[inward],
                    unit.piece.high[inward] - unit.piece.low[inward],
                    drawn.standing,
                    unit.zone,
                    inward == 2U ? (mirrored ? splay.xywz : splay) : float4(0.0F),
                    metal::isfinite(unit.piece.low[inward]) ? unit.piece.low[inward] + from[inward] : 0.0F,
                    inward == 2U ? (level ? float2(0.0F, unit.covered) : float2(unit.covered, 0.0F)) : float2(0.0F)},
                {seen(float3(unit.nominal.high) - float3(unit.nominal.low) - float3(unit.piece.high) + float3(unit.piece.low)),
                    seen(start),
                    grid.tile.laid[0],
                    grid.tile.laid[1],
                    grid.tile.period,
                    level ? face : face.yx,
                    along,
                    4U,
                    0U,
                    0.0F},
                piece,
                whole,
                uint4(unit.low_joints[frame.lanes.x], unit.low_joints[frame.lanes.y], unit.high_joints[frame.lanes.x], unit.high_joints[frame.lanes.y]),
                [&](const float2 point) {
                    const float2 corner = inward == 2U && metal::abs(unit.taper) > 0.0F ? unit.corner(whole, piece, point > piece.xy) : point;
                    return placed(corner);
                },
                count,
                rim);
        };
        const bool here = solid && frame.holds(placed(stands_in(whole, piece)));
        here ? listed() : void();
        return held + 1U;
    };
    const auto aslant = [&](const float side) {
        const float2 reach = 0.5F * (metal::abs(grid.tile.stated[0]) * frame.cell.x + metal::abs(grid.tile.stated[1]) * frame.cell.y);
        return part.unrolled({float3(grid.tile.stated * (middle - start.xy) + side * reach, 0.0F), float3(0.0F), float3(0.0F)}).point;
    };
    const float2 square = float2(frame.square);
    set.swept(turned ? aslant(-1.0F) : cornered(square), turned ? aslant(1.0F) : cornered(square + 1.0F), frame.lanes, 0U, visited);
}

template <typename Corner, typename Inset>
[[gnu::always_inline]] static inline auto inset_corners(const Corner corner, const uint count, const Inset amount) {
    return [=](const uint index) {
        const auto inset = [&](const uint at) {
            const uint previous = (at == 0U ? count : at) - 1U;
            const float3 before = corner(previous);
            const float3 own = corner(at);
            const float3 after = corner(following_corner(at, count));
            const auto nearer = [&](const uint, const float2 point) {
                const Outline_side in = outline_side(before, own.xy, point, previous);
                const Outline_side out = outline_side(own, after.xy, point, at);
                const auto left = [&](const Outline_side side) { return side.level + amount(side, point); };
                const float area = wedge(in.normal, out.normal);
                const float2 step = (left(in) * float2(out.normal.y, -out.normal.x) - left(out) * float2(in.normal.y, -in.normal.x)) * safe_div(1.0F, area);
                return point - (metal::abs(area) > 0x1p-10F ? step : 0.5F * (left(in) * in.normal + left(out) * out.normal));
            };
            return fold(Steps<4U>(), own.xy, nearer);
        };
        const float2 from = inset(index);
        const float bulge = corner(index).z;
        const auto bent = [&] {
            const uint next = following_corner(index, count);
            const float radius = 1.0F / metal::abs(outline_side(corner(index), corner(next).xy, from, 0U).bend);
            return metal::copysign(metal::tan(0.5F * metal::asin(metal::min(0.5F * metal::distance(inset(next), from) / radius, 1.0F))), bulge);
        };
        return float3(from, bulge != 0.0F ? bent() : 0.0F);
    };
}

template <typename Corner>
[[gnu::always_inline]] static inline auto inset_corners(const Corner corner, const uint count, const float2 joint) {
    return inset_corners(corner, count, [=](const Outline_side side, const float2) { return 0.5F * metal::length(side.normal * joint); });
}

static inline auto outlines_listed(const material_units& laid,
    const material_unit_object& wall,
    const uint object,
    const Pattern_period period,
    const constant material_unit_search& search,
    const Search_frame frame,
    const Unit_rows rows) -> void {
    const float2 start = laid.start(wall);
    const Unit_module grid = laid.module(period);
    const float2 middle = frame.low + (float2(frame.square) + 0.5F) * frame.cell - start;
    const Surface_location seen{float3(grid.tile.stated * middle, 0.0F), float3(0.0F), float3(0.0F)};
    const Unit_layout<Unit_distortion> layout{seen, seen, seen, grid, laid, int2(0, 1), start, {}, {}, wall, 0.0F, object, rows.instance};
    const float2 scale(metal::length(grid.tile.laid[0]), metal::length(grid.tile.laid[1]));
    const auto visited = [&](const uint held, const auto& unit) __attribute__((always_inline)) {
        const Unit_frame framed = layout.fitted(unit);
        const material_unit_kind kind = row_at(laid.bond.kinds, unit.outline.row.kind);
        const uint count = unit.outline.count();
        const auto edge = inset_corners(
            [&](const uint index) {
                const float3 own = unit.corner(index);
                return float3(layout.departed(own.xy), own.z);
            },
            count,
            laid.joint);
        const auto listed = [&](const Unit_place& place, const Unit_frame frame_of, const uint own, const uint all, const auto corner) {
            const float2 middle_of = start + grid.tile.laid * frame_of.middle;
            const auto written = [&] {
                const Unit_frame on_wall{middle_of, frame_of.half_extent * scale, safe_normalize(grid.tile.laid * frame_of.axis), frame_of.joint, frame_of.kind};
                const auto placed = [&](const uint index) {
                    const float3 found = corner(index);
                    return float3(start + grid.tile.laid * found.xy, found.z);
                };
                rows.outlined(search,
                    {frame_of.joint, start, grid.tile.laid[0], grid.tile.laid[1], grid.tile.period, 2.0F * frame_of.half_extent, frame_of.axis, own, 0U, 0.0F},
                    laid.drawn(place, wall, object, rows.instance, grid, middle_of),
                    with<&Unit_place::projection>(place, row_at(laid.bond.kinds, place.kind).projection),
                    on_wall,
                    0U,
                    own,
                    all,
                    placed);
            };
            frame.holds(middle_of) ? written() : void();
        };
        const auto ringed = [&] {
            const float2 foot = unit.place(unit.outline.place(float4(unit.outline.row.foot)));
            const float farthest = metal::distance(foot, framed.middle) + metal::length(unit.half_box);
            each(Steps<256U>(farthest / (unit.outline.row.ring * grid.pitch.x) + 1.0F), [&](const uint level) {
                const auto ring = layout.ring(unit, level);
                each(Steps<2048U>(uint(ring.count)), [&](const uint index) {
                    const Unit_wedge wedge = ring.sett(int(index));
                    const auto finished = inset_corners([&](const uint next) { return wedge.corners[next]; }, wedge.count, laid.joint);
                    const float2 half_extent = metal::max(wedge.half_extent - 0.5F * layout.parted(wedge.axis, laid.joint), finest_relief);
                    const auto trimmed = [&](const uint next) { return next < wedge.count ? finished(next) : edge(next - wedge.count); };
                    const Unit_place sett = layout.sett(unit, level, int(index), ring.count);
                    const material_unit_kind stone = row_at(laid.bond.kinds, sett.kind);
                    const bool solid = stone.vacancy == material_vacancy_none && metal::all(metal::abs(wedge.middle - framed.middle) <= unit.half_box + wedge.half_box);
                    solid ? listed(sett, {wedge.middle, half_extent, wedge.axis, laid.joint, stone.name}, wedge.count, wedge.count + count, trimmed) : void();
                });
            });
        };
        const bool solid = kind.vacancy == material_vacancy_none;
        const auto divided = [&] {
            const auto rim = [&](const uint next) {
                const float3 corner = edge(next);
                return float3(start + grid.tile.laid * corner.xy, corner.z);
            };
            const float2 span = layout.spanned(unit.copy.axes, unit.half_box) + 0.5F * frame.cell + metal::length(laid.sides(unit.outline.row.size).xy);
            const bool near = metal::all(metal::abs(grid.tile.laid * framed.middle - middle) <= span);
            near ? bond_listed(laid, wall, object, layout.panel(unit), count, rim, search, frame, rows) : void();
        };
        !solid ? void() : unit.outline.row.inside - 1U < laid.bond.divisions.count ? divided() : unit.outline.row.ring > 0.0F ? ringed() : listed(unit.unit(0U), framed, count, count, edge);
        return held + 1U;
    };
    const float reach = fold(Steps<field_rows_limit>(laid.bond.sizes.count), 0.0F, [&](const uint index, const float held) { return metal::max(held, metal::length(laid.sides(index + 1U).xy)); });
    layout.outlines(middle, metal::length(frame.cell) + reach, 0U, visited);
}

static inline auto zones_listed(const material_units& laid,
    const material_unit_object& wall,
    const uint object,
    const Pattern_period period,
    const constant material_unit_search& search,
    const Search_frame frame,
    const Unit_rows rows) -> void {
    const Unit_module grid = laid.module(period);
    const float2 middle = frame.low + (float2(frame.square) + 0.5F) * frame.cell;
    const uint shared = laid.zones.count;
    const uint count = search.across == 0U && search.up == 1U ? shared + wall.zones.count : 0U;
    const auto placed = [&](const uint index, const float2 near) __attribute__((always_inline)) { return laid.zone(index, wall, float2(0.0F), near, grid); };
    const auto limits = [&](const Zone_rings& rings) {
        const auto& zone = rings.zone;
        const auto reach = [&] {
            const float thickness = metal::max(rings.built(zone.rings.count, 0.0F), rings.built(zone.rings.count, 0.5F * rings.length));
            return metal::length(zone.corner(0U).xy) + rings.length + zone.jamb + thickness + metal::length(grid.course);
        };
        return Zone_limits{zone.limits, float2(zone.place), zone.limits.count > 0U ? reach() : 0.0F};
    };
    const auto cut = [&](const material_zone& zone) __attribute__((always_inline)) { return zone.cut({float3(middle, 0.0F), float3(0.0F), float3(0.0F)}, grid.course); };
    each(Steps<field_rows_limit>(count), [&](const uint index) {
        const auto area = placed(index, middle).first;
        const bool stands = area.lots.count == 0U && area.sides() > 0U;
        const auto ringed = [&](const Placed_zone& nearest, const uint ring) {
            const material_zone zone = nearest.zone();
            const Zone_cut own = cut(zone);
            const material_ring row = zone.rings.first[ring];
            const uint voussoirs = own.rings.voussoirs(ring, own.at.turned);
            const float2 joint(laid.bond.between(row.joint, laid.joint).width);
            const auto listed = [&](const uint voussoir, const uint brick) {
                const Unit_wedge wedge = own.rings.brick(ring, voussoir, voussoirs, brick, metal::float2x2(1.0F));
                const Unit_place place = laid.voussoir(nearest, index, own.rings, ring, voussoir, voussoirs, brick);
                const auto corner = inset_corners([&](const uint next) { return wedge.corners[next]; }, wedge.count, joint);
                const float2 half_extent = metal::max(wedge.half_extent - 0.5F * Unit_layout<Unit_distortion>::parted(wedge.axis, joint), finest_relief);
                const bool solid = row.mortar == 0U && row_at(laid.bond.kinds, place.kind).vacancy == material_vacancy_none;
                solid&& frame.holds(wedge.middle) ? rows.outlined(search,
                                                        {joint, laid.start(wall), float2(1.0F, 0.0F), float2(0.0F, 1.0F), grid.tile.period, 2.0F * half_extent, wedge.axis, wedge.count, 0U, 0.0F},
                                                        laid.drawn(place, wall, object, rows.instance, grid, wedge.middle),
                                                        place,
                                                        {wedge.middle, half_extent, wedge.axis, joint, own.rings.kind(ring, voussoir, voussoirs)},
                                                        row.joint,
                                                        wedge.count,
                                                        wedge.count,
                                                        corner,
                                                        limits(own.rings))
                                                  : void();
            };
            each(Steps<4096U>(voussoirs), [&](const uint voussoir) { each(Steps<64U>(own.rings.bricks(ring, voussoir)), [&](const uint brick) { listed(voussoir, brick); }); });
        };
        const auto cornered = [&](const uint corner)
                                  __attribute__((always_inline)) { return placed(index, frame.low + (float2(frame.square) + float2(uint2(corner, corner >> 1U) & 1U)) * frame.cell); };
        each(Steps<4U>(stands ? 4U : 0U), [&](const uint corner) {
            const Placed_zone nearest = cornered(corner);
            const float2 place(nearest.zone().place);
            const auto alike = [&](const uint earlier, const bool held) { return held || metal::all(float2(cornered(earlier).zone().place) == place); };
            const bool met = fold(Steps<4U>(corner), false, alike);
            each(Steps<field_rows_limit>(met ? 0U : nearest.first.rings.count), [&](const uint ring) { ringed(nearest, ring); });
        });
        const float2 period_of = index < shared ? grid.tile.period : float2(0.0F);
        const auto lined = [&](const uint copy) {
            const int2 way = int2(int(copy % 3U), int(copy / 3U)) - 1;
            const material_zone first = placed(index, middle + float2(way) * period_of).first;
            const uint sides = first.sides();
            const uint2 copies = first.copies();
            const auto written = [&](const uint number) {
                const Placed_zone standing{first, uint2(number % copies.x, number / copies.x)};
                const Zone_cut there = cut(standing.zone());
                const material_zone around = there.rings.zone;
                const auto line = [&](const bool inside, const uint corners, const auto corner) {
                    const Unit_place place{.address = int3(int(inside), int(around.panel != 0U && laid.coursed()), material_leaf_line), .zone = standing.numbered(index)};
                    rows.outlined(search,
                        {float2(0.0F), laid.start(wall), float2(1.0F, 0.0F), float2(0.0F, 1.0F), grid.tile.period, float2(0.0F), float2(1.0F, 0.0F), corners, 0U, 0.0F},
                        {index + 1U, number, 0.0F},
                        place,
                        {float2(around.place), float2(0.0F), float2(1.0F, 0.0F), float2(0.0F), around.name},
                        0U,
                        corners,
                        corners,
                        corner,
                        limits(there.rings));
                };
                const Zone_line back{there.rings, 0.5F * laid.gaps().x};
                const auto soffit = [&](const uint next) {
                    const uint side = sides - 1U - next;
                    return float3(around.along_side(side, 1.0F).place, -around.corner(side).z);
                };
                line(false, back.count(), [&](const uint next) { return back.corner(next); });
                around.closed != 0U && around.jamb <= 0.0F ? line(true, sides, inset_corners(soffit, sides, laid.gaps().xx)) : void();
            };
            each(Steps<material_zone_copies>(sides == 0U || metal::any(way != 0 && period_of <= 0.0F) ? 0U : copies.x * copies.y), written);
        };
        each(Steps<9U>(!stands || metal::any(frame.square != 0) ? 0U
                       : metal::any(period_of > 0.0F)           ? 9U
                                                                : 1U),
            [&](const uint copy) { lined((copy + (metal::any(period_of > 0.0F) ? 0U : 4U)) % 9U); });
    });
}

static inline auto listing_of(const material_units& laid, const material_unit_object& wall) -> material_unit_listing {
    const bool2 ended = float3(wall.high).xy > float3(wall.low).xy;
    const auto rounded = [&](const uint index, const bool found) {
        const material_tile_outline row = laid.bond.tiling.outlines.first[index];
        return found || row.ring > 0.0F || row.inside != 0U;
    };
    const bool rounds = fold(Steps<field_rows_limit>(laid.bond.tiling.outlines.count), false, rounded);
    const bool aslant = laid.angle != 0.0F || !laid.coursed();
    const bool zoned = laid.zones.count + wall.zones.count > 0U;
    const bool loose = wall.edges.count > 0U || zoned || (aslant && metal::any(ended)) || (!laid.coursed() && rounds);
    return !laid.divided() ? material_unit_listing_undivided : loose ? material_unit_listing_loose : material_unit_listing_whole;
}

static inline auto repeat_of(const material_units& laid) -> float2 {
    constexpr float near = 0x1p-10F;
    constexpr uint most = 64U;
    const auto unlike = [&](const float share, const uint times) { return metal::abs(float(times) * share - metal::rint(float(times) * share)) >= near; };
    const shading_pattern_steps steps = laid.steps();
    const float2 up(steps.up);
    const float along = metal::abs(steps.along.x);
    const uint times = fold(Steps<most>(), 1U, [](const uint, const uint held) { return held + 1U; }, [&](const uint held) { return unlike(safe_div(up.x, along), held); });
    const float2 repeat = steps.along.y == 0.0F && laid.angle == 0.0F ? float2(along, metal::abs(up.y) * float(times)) : float2(0.0F);
    return metal::select(float2(0.0F), repeat, repeat < float(most) * laid.pitch());
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_units, &material_units::bond, &material_units::zones, &material_units::crown, &material_units::works);
MATERIAL_SPACINGS(material_units);
MATERIAL_STAGE(material_pointing);
MATERIAL_STAGE(material_joint_filler);
MATERIAL_STAGE(material_bevel);
MATERIAL_STAGE(material_shade_variation);
MATERIAL_LOSS(material_lost_units);

[[kernel]] void material_bond_fitted(device material_units& stated [[buffer(0)]], constant material_region& region [[buffer(1)]]) {
    const material_units laid = stated;
    stated.fit = laid.fitted(period_of(region));
}

[[kernel, host_name("material_units_units_measured")]] void units_measured(
    device material_units& stated [[buffer(0)]], constant material_unit_site& site [[buffer(1)]], device material_unit_measure& measure [[buffer(2)]]) {
    material_units laid = stated;
    laid.fit = laid.fitted(Pattern_period(float2(site.tile), site.stretch));
    stated.fit = laid.fit;
    const material_unit_object wall = laid.owner(site.object);
    const bool3 ended = float3(wall.high) > float3(wall.low);
    const auto longer = [&](const uint index, const float held) {
        return metal::max(held, metal::max3(laid.bond.sizes.first[index].size[0], laid.bond.sizes.first[index].size[1], laid.bond.sizes.first[index].size[2]));
    };
    const float side = fold(Steps<field_rows_limit>(laid.bond.sizes.count), metal::max3(laid.sides().x, laid.sides().y, laid.sides().z), longer);
    const auto reached = [&](const uint index, const float held) {
        const float4 box = Tile_outline{laid.bond.tiling.outlines.first[index], laid.pitch()}.box();
        return metal::max3(held, box.z - box.x, box.w - box.y);
    };
    const float outlined = fold(Steps<field_rows_limit>(laid.bond.tiling.outlines.count), 0.0F, reached) + metal::max(laid.joint.x, laid.joint.y);
    const float3 largest(laid.coursed() ? side : metal::max(side, outlined));
    const auto smaller = [&](const uint index, const float2 held) {
        const material_tile_outline row = laid.bond.tiling.outlines.first[index];
        return row.inside != 0U ? metal::min(held, laid.sides(row.size).xy + laid.joint) : held;
    };
    const float2 square = fold(Steps<field_rows_limit>(laid.bond.tiling.outlines.count), laid.pitch(), smaller);
    measure = material_unit_measure{
        listing_of(laid, wall),
        float3(square, laid.sides().z),
        largest,
        metal::select(float3(-INFINITY, -INFINITY, 0.0F), float3(wall.low), ended),
        metal::select(float3(INFINITY), float3(wall.high), ended),
        metal::select(repeat_of(laid), float2(site.tile), float2(site.tile) > 0.0F),
        laid.widest() * (1.0F + site.stretch)
    };
}

[[kernel, host_name("material_units_units_listed")]] void units_listed(const device material_units& stated [[buffer(0)]],
    constant material_unit_site& site [[buffer(1)]],
    constant material_unit_search& search [[buffer(2)]],
    device metal::atomic_uint* totals [[buffer(3)]],
    device material_set_unit* units [[buffer(4)]],
    device material_set_corner* corners [[buffer(5)]],
    device material_unit_seat* seats [[buffer(6)]]) {
    const material_units laid = stated;
    const material_unit_object wall = laid.owner(site.object);
    const Pattern_period period(float2(site.tile), site.stretch);
    const Search_frame frame = Search_frame::of(search, grid_position());
    const Unit_rows rows{totals, units, corners, seats, laid, site.instance};
    const uint drawer = laid.named(site.object, site.instance);
    const bool front = search.across == 0U && search.up == 1U;
    const auto listed = [&](const uint number) {
        const float2 middle = frame.low + (float2(frame.square) + 0.5F) * frame.cell;
        const Laid_panel part = laid.panel(number, wall, middle - laid.start(wall), laid.module(period));
        bond_listed(laid, wall, drawer, part, 0U, [](const uint) { return float3(0.0F); }, search, frame, rows);
    };
    laid.coursed() ? listed(0U) : outlines_listed(laid, wall, drawer, period, search, frame, rows);
    each(Steps<field_rows_limit>(laid.coursed() && front ? laid.zones.count + wall.zones.count : 0U), [&](const uint index) {
        const material_zone zone = index < laid.zones.count ? laid.zones.first[index] : wall.zones.first[index - laid.zones.count];
        zone.lots.count == 0U && zone.panel != 0U && zone.sides() > 0U ? listed(index + 1U) : void();
    });
    zones_listed(laid, wall, drawer, period, search, frame, rows);
}

[[kernel, host_name("material_units_units_placed")]] void units_placed(const device material_units& stated [[buffer(0)]],
    constant material_unit_site& site [[buffer(1)]],
    const device material_set_unit* units [[buffer(2)]],
    const device material_set_corner* corners [[buffer(3)]],
    const device material_unit_seat* seats [[buffer(4)]],
    device material_set_unit* placed [[buffer(5)]],
    device material_set_corner* points [[buffer(6)]],
    const device material_fired_clay* firing [[buffer(7)]]) {
    const uint number = grid_index().x;
    const material_units laid = stated;
    const material_set_unit unit = units[number];
    const material_unit_seat seat = seats[number];
    const bool line = unit.address[2] == material_leaf_line;
    const metal::float2x2 wall(float2(seat.along), float2(seat.up));
    const metal::float2x2 local = inverted(wall);
    const float2 middle(unit.middle);
    const float2 origin(seat.origin);
    const float2 first = laid.start(laid.owner(site.object));
    const Unit_frame frame{middle, 0.5F * float2(seat.size), float2(seat.axis), float2(seat.joint), unit.kind};
    const material_tolerance by = laid.worked<&material_unit_work::tolerance, &material_units::tolerance>(unit.kind);
    const auto pose = Unit_layout<Unit_distortion>::Unit_pose::of(by, cell_words(unit.element), 0.5F * frame.joint);
    const auto fired = [&] {
        const material_kiln kiln = firing->kiln;
        const material_clay_rows clays = firing->clays;
        return kiln.distorted({unit.element, 0U, unit.kind, unit.lot, unit.standing + 0.5F}, clays);
    };
    const Unit_distortion change = site.fired != 0U && !line ? fired() : Unit_distortion{};
    const float2 drawing = pose.departure(by.wander);
    const auto at = [&](const float2 point) { return Surface_location{float3(point, 0.0F), float3(0.0F), float3(0.0F), 1.0F, {{float3(site.tile.x, 0.0F, 0.0F), float3(0.0F, site.tile.y, 0.0F)}}}; };
    const auto drift = [&](const float2 point) {
        const auto closer = [&](const uint, const float2 guess) { return guess + (point - first - laid.drifted(at(guess - first)).point.xy); };
        return laid.tolerance.drift * laid.tolerance.span > 0.0F ? fold(Steps<5U>(), point, closer) : point;
    };
    const auto corner = [&](const uint index) -> material_set_corner { return corners[unit.first_corner + index]; };
    const auto way = [&](const float2 point) { return middle + wall * (pose.shift + pose.turned * point); };
    const auto drawn = [&](const float2 point) {
        const auto variation = Unit_layout<Unit_distortion>::outline_variation(laid, float2(seat.period), at(way(point) - origin), branch(laid.seed, 3U));
        return metal::dot(variation.value(), drawing);
    };
    const float winding = wedge(wall[0], wall[1]) < 0.0F ? -1.0F : 1.0F;
    const auto setback = [&](const Outline_side side, const float2 point) {
        const float amount = pose.setback(frame, change, varying_direction(side.normal, 0.0F)).value;
        return corner(side.index).sawn != 0U ? metal::dot(side.normal, pose.shift) : winding * (amount + (by.wander > 0.0F ? drawn(point) : 0.0F));
    };
    const auto stated_at = [&](const uint index) {
        const material_set_corner found = corner(index);
        return float3(local * (float2(found.place) - middle), found.bulge);
    };
    const auto inset = inset_corners(stated_at, seat.own, setback);
    const auto side = [&](const uint index, const uint written) {
        const uint next = following_corner(index, unit.corner_count, seat.own, line || unit.address[2] == material_leaf_voussoir);
        const material_set_corner from = corner(index);
        const material_set_corner to = corner(next);
        const bool fixed = line || index >= seat.own;
        const uint count = side_steps(from, to, seat.step);
        const float3 start = fixed ? float3(float2(from.place), from.bulge) : inset(index);
        const float3 end = fixed ? float3(float2(to.place), to.bulge) : inset(next);
        const auto sample = [&](const uint part) {
            const float share = float(part) / float(count);
            const float turn = curve_side_turn(start.z) * share;
            const auto bent = [&] {
                const Outline_side arc = outline_side(start, end.xy, start.xy, index);
                return start.xy + (rotation(turn) * arc.normal - arc.normal) / arc.bend;
            };
            const float2 point = start.z == 0.0F ? metal::mix(start.xy, end.xy, share) : bent();
            const auto wandering = [&] {
                const float3 source = stated_at(index);
                const float2 beyond = stated_at(next).xy;
                const Outline_side own = outline_side(source, beyond, point, index);
                const auto closer = [&](const uint, const float2 guess) { return point - own.normal * (own.level + setback(own, guess)); };
                return fold(Steps<4U>(), point, closer);
            };
            const float2 found = fixed ? point : way(part != 0U && by.wander > 0.0F && from.sawn == 0U ? wandering() : point);
            points[seat.first + written + part] =
                material_set_corner{drift(found), count == 1U ? start.z : metal::tan(0.25F * curve_side_turn(start.z) / float(count)), from.ring, from.sawn, from.joint};
        };
        each(Steps<field_rows_limit>(count), sample);
        return written + count;
    };
    const uint count = fold(Steps<field_rows_limit>(unit.corner_count), 0U, side);
    const float2 size = 2.0F * pose.extent(frame, change) * safe_div(float2(unit.size), float2(seat.size));
    const material_set_unit moved = with<&material_set_unit::middle, &material_set_unit::along, &material_set_unit::size, &material_set_unit::projection>(
        unit, packed_float2(drift(way(0.0F))), packed_float2(safe_normalize(wall * pose.turned * frame.axis)), packed_float2(size), unit.projection + pose.proud);
    placed[number] = with<&material_set_unit::first_corner, &material_set_unit::corner_count>(line ? unit : moved, seat.first, count);
}
