#include "graphics/materials/ceramics/fired_clay.h"
#include "graphics/materials/forming.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/reduction.h"

#include "joints.h"
#include "unit_finish.h"
#include "unit_list.h"
#include "units.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint most_unit_corners MEANING("The line around a zone, with a back and a soffit or 4 corners of jambs, then 4 corners for each limit") = 7U * field_rows_limit + 4U;

// --- [TYPES] ---------------------------------------------------------------------------

static inline auto following_corner(const uint index, const uint count, const uint own = 0U, const bool limits = false) -> uint {
    const uint first = index < own ? 0U : limits ? index - (index - own) % 4U : own;
    const uint end = index < own ? own : limits ? first + 4U : count;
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
    float2 thick MEANING("Thickness of all its rings at the crown and at the springing");
    float gap MEANING("Half the joint the units keep from it");

    auto count() const -> uint {
        const uint sides = material_zone::sides_of(rings.zone);
        return 2U * sides + (rings.zone.closed != 0U ? 0U : rings.zone.jamb > 0.0F ? 4U : sides + 1U);
    }

    auto corner(const uint index) const -> float3 {
        const auto& zone = rings.zone;
        const uint sides = material_zone::sides_of(zone);
        const bool open = zone.closed == 0U;
        const auto back = [&](const uint next) {
            const uint side = next / 2U;
            const float share = float(next % 2U);
            const float length = zone.side_length(side);
            const float past = open && next == 0U ? -gap : open && next + 1U == 2U * sides ? gap : 0.0F;
            const float before = fold(Steps<field_rows_limit>(side), 0.0F, [&](const uint passed, const float held) { return held + zone.side_length(passed); });
            const Curve_station on_side = zone.along_side(side, share);
            const Curve_station at = past != 0.0F ? zone.along_side(side, share + safe_div(past * metal::length(zone.bedded(on_side).outward), length)) : on_side;
            const float2 outward = zone.along_side(following_corner(side, sides), 0.0F).outward;
            const float kink = metal::precise::atan2(wedge(at.outward, outward), metal::dot(at.outward, outward));
            const bool ends = open && side + 1U == sides;
            const float bulge = next % 2U == 0U ? zone.corner(side).z : ends ? 0.0F : metal::tan(0.25F * kink);
            return float3(at.place + zone.bedded(at).outward * (rings.at(thick, before + share * length) + gap), bulge);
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

struct Search_frame {
    int2 lanes;
    float2 cell;
    float2 low;
    int2 square;

    static auto of(const constant material_unit_search& search, const uint2 number) -> Search_frame {
        return {int2(int(search.across), int(search.up)), float2(search.cell), float2(search.low[search.across], search.low[search.up]), int2(number)};
    }

    auto center() const -> float2 { return low + (float2(square) + 0.5F) * cell; }

    auto corner(const uint index) const -> float2 { return low + (float2(square) + float2(uint2(index, index >> 1U) & 1U)) * cell; }

    auto holds(const float2 middle) const -> bool { return metal::all(int2(metal::floor((middle - low) / cell)) == square); }
};

struct Unit_rows {
    device metal::atomic_uint* totals;
    device material_set_unit* units;
    device material_set_corner* vertices;
    device material_unit_seat* seats;
    const material_units& laid;
    const material_unit_object& wall;
    const constant material_unit_search& search;
    const Search_frame& frame;
    uint object;
    uint instance;

    template <typename Rim>
    auto bond_listed(const Laid_panel& part, const uint count, const Rim rim) const -> void;

    auto outlines_listed(const Unit_module& grid) const -> void;
    auto zones_listed(const Unit_module& grid) const -> void;

    auto fail(const uint reason = 1U) const -> void { metal::atomic_fetch_or_explicit(&totals[3], reason, metal::memory_order_relaxed); }

    template <typename Corner>
    auto write(const material_set_unit& unit, const material_unit_seat& seat, const uint count, const Corner& corner) const -> void {
        const uint2 row = reserved(totals[0], 1UL, ~0U);
        const uint2 outline = reserved(totals[1], count, ~0U);
        const uint at = row.x;
        const uint first = outline.x;
        const auto store = [&] {
            units[at] = with<&material_set_unit::first_corner, &material_set_unit::corner_count, &material_set_unit::region>(unit, first, count, search.region);
            each(Steps<most_unit_corners>(count), [&](const uint index) { vertices[first + index] = corner(index); });
            const auto seated = [&] {
                const material_tolerance by = laid.worked<&material_unit_work::tolerance, &material_units::tolerance>(unit.kind);
                const float step = by.bow > 0.0F && unit.address[2] != material_leaf_line ? metal::max(finest_relief, 0.125F * seat.size[0]) : INFINITY;
                const auto measured = [&](const uint index, const ulong held) {
                    const uint next = following_corner(index, count, seat.own, unit.address[2] == material_leaf_voussoir);
                    return held + ulong(side_steps(vertices[first + index], vertices[first + next], step));
                };
                const ulong points = metal::isfinite(step) ? fold(Steps<most_unit_corners>(count), 0UL, measured) : ulong(count);
                const uint2 placed = reserved(totals[2], points, ~0U);
                placed.y != 0U ? fail(placed.y) : void(seats[at] = with<&material_unit_seat::first, &material_unit_seat::step>(seat, placed.x, step));
            };
            search.state == material_unit_state_laid ? seated() : void();
        };
        const bool fits = at < search.unit_capacity && first <= search.corner_capacity && count <= search.corner_capacity - first;
        const uint failure = row.y | outline.y;
        failure != 0U ? fail(failure) : fits ? store() : void();
    }

    MEANING("Writes a unit by its corners, those past its own the line that trims it, each side of its own facing one joint") template <typename Corner>
    [[gnu::always_inline]] auto outlined(
        const material_unit_seat seat, const Unit_draw drawn, const Unit_place& place, const Unit_frame bounds, const uint joint, const uint count, const Corner corner, const Zone_limits limits = {})
        const -> void {
        const float depth = laid.sides().z;
        const material_set_unit unit{
            .middle = bounds.middle,
            .along = bounds.axis,
            .size = 2.0F * bounds.half_extent,
            .element = drawn.element,
            .kind = bounds.kind,
            .lot = drawn.lot,
            .address = {place.address[0], place.address[1], place.address[2]},
            .projection = place.projection,
            .depth = depth,
            .piece_depth = depth,
            .standing = drawn.standing - 0.5F,
            .zone = place.zone
        };
        const uint inner = uint(count > seat.own);
        const auto listed = [&] {
            write(unit, seat, count + 4U * limits.rows.count, [&](const uint index) {
                const float3 found = index < count ? corner(index) : limits.corner(index - count);
                const uint ring = index < count ? 0U : inner + (index - count) / 4U;
                return material_set_corner{found.xy, found.z, ushort(index < seat.own ? 0U : uint(material_corner_trimming) + ring), 0U, uchar(index < seat.own ? metal::min(joint, 255U) : 0U)};
            });
        };
        limits.rows.count + inner <= uint(material_corner_trimming) ? listed() : fail();
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Place within a piece nearest the middle of its whole unit, short of the high sides, which belong to the square beyond") static inline auto stands_in(const float4 whole, const float4 piece)
    -> float2 {
    constexpr float inward = 0x1p-13F;
    return metal::clamp(0.5F * (whole.xy + whole.zw), piece.xy, metal::max(piece.xy, piece.zw - inward));
}

template <typename Rim>
inline auto Unit_rows::bond_listed(const Laid_panel& part, const uint count, const Rim rim) const -> void {
    const float2 middle = frame.center();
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
        const material_unit_kind kind = row_at(laid.bond.kinds, unit.kind);
        const bool solid = metal::all(piece.zw > piece.xy) && metal::all(metal::isfinite(whole.zw - whole.xy)) && kind.vacancy == material_vacancy_none;
        const auto listed = [&] {
            const uint inward = 3U - search.across - search.up;
            const float2 face = whole.zw - whole.xy;
            const bool level = face.x >= face.y;
            const float2 extent = level ? face : face.yx;
            const bool homes = turned && metal::any(grid.tile.period > 0.0F);
            const float2 center = 0.5F * (whole.xy + whole.zw);
            const Unit_place home = homes ? with<&Unit_place::address>(unit, set.address(grid.tile.homed(center))) : unit;
            const Unit_draw drawn = laid.drawn(home, wall, object, instance, grid, placed(center));
            const float2 along = level ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F);
            const float4 splay = level ? unit.splay : unit.splay.zwyx;
            const float3 sides = laid.sides(unit.size);
            const bool4 sawn(piece.xy > whole.xy, piece.zw < whole.zw);
            const uint4 joints(unit.low_joints[frame.lanes.x], unit.low_joints[frame.lanes.y], unit.high_joints[frame.lanes.x], unit.high_joints[frame.lanes.y]);
            write(
                material_set_unit{
                    .middle = placed(center),
                    .along = turned ? safe_normalize(grid.tile.laid * along) : along,
                    .size = extent,
                    .element = drawn.element,
                    .kind = kind.name,
                    .lot = drawn.lot,
                    .address = {home.address[0], home.address[1], home.address[2]},
                    .projection = unit.projection,
                    .depth = unit.whole.high[inward] - unit.whole.low[inward],
                    .piece_depth = unit.piece.high[inward] - unit.piece.low[inward],
                    .standing = drawn.standing - 0.5F,
                    .splay = inward == 2U ? (mirrored ? splay.xywz : splay) : float4(0.0F),
                    .stock = unit.covered > 0.0F ? float3(face.x, face.y + unit.covered, sides.z) : sides,
                    .zone = unit.zone,
                    .inset = metal::isfinite(unit.piece.low[inward]) ? unit.piece.low[inward] + from[inward] : 0.0F,
                    .covered = inward == 2U ? along.yx * unit.covered : float2(0.0F)
                },
                {seen(float3(unit.nominal.high) - float3(unit.nominal.low) - float3(unit.piece.high) + float3(unit.piece.low)),
                    seen(start),
                    grid.tile.laid[0],
                    grid.tile.laid[1],
                    grid.tile.period,
                    extent,
                    along,
                    4U,
                    0U,
                    0.0F},
                4U + count,
                [&](const uint index) {
                    const uint point = mirrored ? 3U - index : index;
                    const bool2 beyond(point == 1U || point == 2U, point > 1U);
                    const uint side = (point + uint(!mirrored)) % 4U;
                    const auto trim = [&] {
                        const float3 corner = rim(index - 4U);
                        return material_set_corner{corner.xy, corner.z, material_corner_trimming, 0U, 0U};
                    };
                    return index >= 4U ? trim() : material_set_corner{placed(metal::select(piece.xy, piece.zw, beyond)), 0.0F, 0U, uchar(sawn[side]), uchar(metal::min(joints[side], 255U))};
                });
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

inline auto Unit_rows::outlines_listed(const Unit_module& grid) const -> void {
    const float2 start = laid.start(wall);
    const float2 middle = frame.center() - start;
    const Surface_location seen{float3(grid.tile.stated * middle, 0.0F), float3(0.0F), float3(0.0F)};
    const Unit_layout<Unit_distortion> layout{seen, seen, grid, laid, int2(0, 1), start, {}, wall, 0.0F, object, instance};
    const float2 scale(metal::length(grid.tile.laid[0]), metal::length(grid.tile.laid[1]));
    const float2 half_cell = layout.spanned(grid.tile.stated, 0.5F * frame.cell);
    const auto room = [&](const material_tile_outline& row) { return half_cell + (row.inside - 1U < laid.bond.divisions.count ? metal::length(laid.sides(row.size).xy) : row.ring * grid.pitch.x); };
    const auto listed = [&](const Unit_place& place, const Unit_frame frame_of, const uint own, const uint all, const auto corner) {
        const float2 middle_of = start + grid.tile.laid * frame_of.middle;
        const auto written = [&] {
            const Unit_frame on_wall{middle_of, frame_of.half_extent * scale, safe_normalize(grid.tile.laid * frame_of.axis), frame_of.joint, frame_of.kind};
            const auto placed = [&](const uint index) {
                const float3 found = corner(index);
                return float3(start + grid.tile.laid * found.xy, found.z);
            };
            outlined({frame_of.joint, start, grid.tile.laid[0], grid.tile.laid[1], grid.tile.period, 2.0F * frame_of.half_extent, frame_of.axis, own, 0U, 0.0F},
                laid.drawn(place, wall, object, instance, grid, middle_of),
                with<&Unit_place::projection>(place, row_at(laid.bond.kinds, place.kind).projection),
                on_wall,
                0U,
                all,
                placed);
        };
        frame.holds(middle_of) ? written() : void();
    };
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
        const auto ringed = [&] {
            const float farthest = metal::distance(unit.foot(), framed.middle) + metal::length(unit.half_box);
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
            const bool near = metal::all(metal::abs(framed.middle - seen.point.xy) <= unit.half_box + room(unit.outline.row));
            near ? bond_listed(layout.panel(unit), count, rim) : void();
        };
        !solid ? void() : unit.outline.row.inside - 1U < laid.bond.divisions.count ? divided() : unit.outline.row.ring > 0.0F ? ringed() : listed(unit.unit(0U), framed, count, count, edge);
        return held + 1U;
    };
    const auto fitted = [&](const uint held, const Unit_place& place, const Unit_frame frame_of, const Fitted_stone& stone, const material_vacancy vacancy) {
        const auto edge = inset_corners([&](const uint index) { return stone.corner(index); }, stone.sides, laid.joint);
        vacancy == material_vacancy_none ? listed(place, frame_of, stone.sides, stone.sides, edge) : void();
        return held + 1U;
    };
    material_interlocking(laid.bond.tiling) ? layout.stones(half_cell, 0U, fitted) : layout.outlines(middle, room, 0U, visited);
}

inline auto Unit_rows::zones_listed(const Unit_module& grid) const -> void {
    const float2 middle = frame.center();
    const uint shared = laid.zones.count;
    const uint count = search.across == 0U && search.up == 1U ? shared + wall.zones.count : 0U;
    const auto placed = [&](const uint index, const float2 near) __attribute__((always_inline)) { return laid.zone(index, wall, float2(0.0F), near, grid); };
    const auto limits = [&](const Zone_rings& rings, const float2 thick) {
        const auto& zone = rings.zone;
        const float reach = zone.limits.count > 0U ? metal::length(zone.corner(0U).xy) + rings.length + zone.jamb + metal::max(thick.x, thick.y) + metal::length(grid.course) : 0.0F;
        return Zone_limits{zone.limits, float2(zone.place), reach};
    };
    const auto cut = [&](const material_zone& zone) __attribute__((always_inline)) { return zone.cut({float3(middle, 0.0F), float3(0.0F), float3(0.0F)}, grid.course); };
    each(Steps<material_zone_stride>(count), [&](const uint index) {
        const device material_zone& area = laid.zone_at(index, wall);
        const uint sides = material_zone::sides_of(area);
        const uint2 copies = area.copies();
        const bool laid_apart = area.lots.count == 0U && sides > 0U;
        const bool stands = laid_apart && copies.x <= uint(material_zone_copies) / copies.y;
        laid_apart && !stands ? fail() : void();
        const float2 period_of = index < shared ? grid.tile.period : float2(0.0F);
        const auto ringed = [&](const Placed_zone& nearest, const Zone_cut& own, const Zone_limits& limit, const uint ring) {
            const material_ring row = own.rings.zone.rings.first[ring];
            const auto heights = own.rings.heights(ring);
            const uint voussoirs = own.rings.voussoirs(ring, own.at.turned, heights);
            const float2 joint(laid.bond.between(row.joint, laid.joint).width);
            const auto listed = [&](const uint voussoir, const uint brick) {
                const Unit_wedge wedge = own.rings.brick(ring, voussoir, voussoirs, brick, heights, metal::float2x2(1.0F));
                const Unit_place place = laid.voussoir(nearest, index, own.rings, ring, voussoir, voussoirs, brick);
                const auto corner = inset_corners([&](const uint next) { return wedge.corners[next]; }, wedge.count, joint);
                const float2 half_extent = metal::max(wedge.half_extent - 0.5F * Unit_layout<Unit_distortion>::parted(wedge.axis, joint), finest_relief);
                const bool solid = row.mortar == 0U && row_at(laid.bond.kinds, place.kind).vacancy == material_vacancy_none;
                solid&& frame.holds(wedge.middle) ? outlined({joint, laid.start(wall), float2(1.0F, 0.0F), float2(0.0F, 1.0F), grid.tile.period, 2.0F * half_extent, wedge.axis, wedge.count, 0U, 0.0F},
                                                        laid.drawn(place, wall, object, instance, grid, wedge.middle),
                                                        place,
                                                        {wedge.middle, half_extent, wedge.axis, joint, own.rings.kind(ring, voussoir, voussoirs)},
                                                        row.joint,
                                                        wedge.count,
                                                        corner,
                                                        limit)
                                                  : void();
            };
            each(Steps<4096U>(voussoirs), [&](const uint voussoir) { each(Steps<64U>(own.rings.bricks(ring, voussoir)), [&](const uint brick) { listed(voussoir, brick); }); });
        };
        const uint probes = !stands || area.rings.count == 0U ? 0U : metal::any(period_of > 0.0F) || metal::any(uint2(area.columns, area.rows) > 1U) ? 4U : 1U;
        fold(Steps<4U>(probes), metal::array<float2, 4>{}, [&](const uint corner, metal::array<float2, 4> seen) {
            const Placed_zone nearest = placed(index, frame.corner(corner));
            const material_zone zone = nearest.zone();
            const float2 place(zone.place);
            const bool met = fold(Steps<4U>(corner), false, [&](const uint earlier, const bool held) { return held || metal::all(seen[earlier] == place); });
            const auto listed_zone = [&] {
                const Zone_cut own = cut(zone);
                const Zone_limits limit = limits(own.rings, zone.limits.count > 0U ? own.rings.ends(zone.rings.count) : float2(0.0F));
                each(Steps<field_rows_limit>(zone.rings.count), [&](const uint ring) { ringed(nearest, own, limit, ring); });
            };
            met ? void() : listed_zone();
            seen[corner] = place;
            return seen;
        });
        const int2 radius = int2(period_of > 0.0F);
        const uint2 span = uint2(2 * radius + 1);
        const auto lined = [&](const uint copy) {
            const int2 way = int2(uint2(copy % span.x, copy / span.x)) - radius;
            const material_zone first = placed(index, middle + float2(way) * period_of).first;
            const auto written = [&](const uint number) {
                const Placed_zone standing{first, uint2(number % copies.x, number / copies.x)};
                const Zone_cut there = cut(standing.zone());
                const material_zone around = there.rings.zone;
                const float2 thick = there.rings.ends(around.rings.count);
                const Zone_limits limit = limits(there.rings, thick);
                const auto line = [&](const bool inside, const uint corners, const auto corner) {
                    const Unit_place place{.address = int3(int(inside), int(around.panel != 0U && laid.coursed()), material_leaf_line), .zone = standing.numbered(index)};
                    outlined({float2(0.0F), laid.start(wall), float2(1.0F, 0.0F), float2(0.0F, 1.0F), grid.tile.period, float2(0.0F), float2(1.0F, 0.0F), corners, 0U, 0.0F},
                        {index + 1U, number, 0.0F},
                        place,
                        {float2(around.place), float2(0.0F), float2(1.0F, 0.0F), float2(0.0F), around.name},
                        0U,
                        corners,
                        corner,
                        limit);
                };
                const Zone_line back{there.rings, thick, 0.5F * laid.gaps().x};
                const auto soffit = [&](const uint next) {
                    const uint side = sides - 1U - next;
                    return float3(around.along_side(side, 1.0F).place, -around.corner(side).z);
                };
                line(false, back.count(), [&](const uint next) { return back.corner(next); });
                around.closed != 0U && around.jamb <= 0.0F ? line(true, sides, inset_corners(soffit, sides, laid.gaps().xx)) : void();
            };
            each(Steps<material_zone_copies>(copies.x * copies.y), written);
        };
        each(Steps<9U>(stands && metal::all(frame.square == 0) ? span.x * span.y : 0U), lined);
    });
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
    return material_interlocking(laid.bond.tiling) ? float2(0.0F) : metal::select(float2(0.0F), repeat, repeat < float(most) * laid.pitch());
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
    struct Outlines_measure {
        float2 square;
        float span;
        bool rounds;
    };

    const Pattern_period period(float2(site.tile), site.stretch);
    material_units laid = stated;
    laid.fit = laid.fitted(period);
    stated.fit = laid.fit;
    const material_unit_object wall = laid.owner(site.object);
    const bool3 ended = float3(wall.high) > float3(wall.low);
    const float2 pitch = laid.pitch();
    const auto longer = [&](const uint index, const float held) {
        return metal::max(held, metal::max3(laid.bond.sizes.first[index].size[0], laid.bond.sizes.first[index].size[1], laid.bond.sizes.first[index].size[2]));
    };
    const float side = fold(Steps<field_rows_limit>(laid.bond.sizes.count), metal::max3(laid.sides().x, laid.sides().y, laid.sides().z), longer);
    const auto measured = [&](const uint index, const Outlines_measure held) {
        const material_tile_outline row = laid.bond.tiling.outlines.first[index];
        const float4 box = Tile_outline{row, pitch}.box();
        return Outlines_measure{
            row.inside != 0U ? metal::min(held.square, laid.sides(row.size).xy + laid.joint) : held.square,
            metal::max3(held.span, box.z - box.x, box.w - box.y),
            held.rounds || row.ring > 0.0F || row.inside != 0U
        };
    };
    const Outlines_measure outlines = fold(Steps<field_rows_limit>(laid.bond.tiling.outlines.count), Outlines_measure{pitch, 0.0F, false}, measured);
    const float outlined = outlines.span + metal::max(laid.joint.x, laid.joint.y);
    const bool coursed = laid.coursed();
    const float3 largest(material_interlocking(laid.bond.tiling) ? 2.0F * metal::max(pitch.x, pitch.y) : coursed ? side : metal::max(side, outlined));
    const bool aslant = laid.angle != 0.0F || !coursed;
    const bool loose = wall.edges.count > 0U || laid.zones.count + wall.zones.count > 0U || (aslant && metal::any(ended.xy)) || (!coursed && outlines.rounds);
    const material_unit_listing listing = !laid.divided() ? material_unit_listing_undivided : loose ? material_unit_listing_loose : material_unit_listing_whole;
    const auto turned = [&] {
        const metal::float2x2 axes = metal::transpose(laid.module(period).tile.stated);
        return 1.0F / metal::max(metal::abs(axes[0]) / pitch.x, metal::abs(axes[1]) / pitch.y);
    };
    measure = material_unit_measure{
        listing,
        float3(laid.angle != 0.0F && laid.fit.pitch.x > 0.0F ? turned() : outlines.square, laid.sides().z),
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
    const Unit_module grid = laid.module(Pattern_period(float2(site.tile), site.stretch));
    const Search_frame frame = Search_frame::of(search, grid_position());
    const Unit_rows rows{totals, units, corners, seats, laid, wall, search, frame, laid.named(site.object, site.instance), site.instance};
    const bool front = search.across == 0U && search.up == 1U;
    const auto listed = [&](const uint number) {
        const Laid_panel part = laid.panel(number, wall, frame.center() - laid.start(wall), grid);
        rows.bond_listed(part, 0U, [](const uint) { return float3(0.0F); });
    };
    laid.coursed() ? listed(0U) : rows.outlines_listed(grid);
    each(Steps<material_zone_stride>(laid.coursed() && front ? laid.zones.count + wall.zones.count : 0U), [&](const uint index) {
        const device material_zone& area = laid.zone_at(index, wall);
        area.lots.count == 0U && area.panel != 0U && material_zone::sides_of(area) > 0U ? listed(index + 1U) : void();
    });
    rows.zones_listed(grid);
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
    const material_set_unit unit = units[number];
    const material_unit_seat seat = seats[number];
    const auto corner = [&](const uint index) -> material_set_corner { return corners[unit.first_corner + index]; };
    const auto copy_line = [&] {
        each(Steps<most_unit_corners>(unit.corner_count), [&](const uint index) { points[seat.first + index] = corner(index); });
        placed[number] = with<&material_set_unit::first_corner, &material_set_unit::corner_count>(unit, seat.first, unit.corner_count);
    };
    const auto place_unit = [&] {
        const material_units laid = stated;
        const metal::float2x2 wall(float2(seat.along), float2(seat.up));
        const metal::float2x2 local = inverted(wall);
        const float2 middle(unit.middle);
        const float2 relative = middle - float2(seat.origin);
        const Unit_frame frame{middle, 0.5F * float2(seat.size), float2(seat.axis), float2(seat.joint), unit.kind};
        const material_tolerance by = laid.worked<&material_unit_work::tolerance, &material_units::tolerance>(unit.kind);
        const float2 period(seat.period);
        const float2 home = Repeating_lattice{.stated = local, .laid = wall, .period = period}.homed(local * relative);
        const auto pose = Unit_layout<Unit_distortion>::Unit_pose::of(by, cell_words(unit.element), frame, laid.course_offset(home, period.x, frame.joint.y));
        const auto fired = [&] {
            const material_kiln kiln = firing->kiln;
            const material_clay_rows clays = firing->clays;
            return kiln.distorted({unit.element, 0U, unit.kind, unit.lot, unit.standing + 0.5F}, clays);
        };
        const Unit_distortion change = site.fired != 0U ? fired() : Unit_distortion{};
        const auto way = [&](const float2 point) { return middle + wall * (pose.shift + pose.turned * point); };
        const float winding = wedge(wall[0], wall[1]) < 0.0F ? -1.0F : 1.0F;
        const auto setback = [&](const Outline_side side, const float2 point) {
            const float amount = pose.setback(frame, change, varying_direction(side.normal, 0.0F), Dual<2>(metal::dot(point, frame.axis))).value;
            return corner(side.index).sawn != 0U ? metal::dot(side.normal, pose.shift) : winding * amount;
        };
        const auto stated_at = [&](const uint index) {
            const material_set_corner found = corner(index);
            return float3(local * (float2(found.place) - middle), found.bulge);
        };
        const auto inset = inset_corners(stated_at, seat.own, setback);
        const auto side = [&](const uint index, const uint written) {
            const material_set_corner from = corner(index);
            const uint next = following_corner(index, unit.corner_count, seat.own, unit.address[2] == material_leaf_voussoir);
            const bool fixed = index >= seat.own;
            const uint count = side_steps(from, corner(next), seat.step);
            const auto point_at = [&](const uint at) { return fixed ? float3(float2(corner(at).place), corner(at).bulge) : inset(at); };
            const float3 start = point_at(index);
            const auto write = [&](const uint part, const float2 point, const float bulge) {
                points[seat.first + written + part] = material_set_corner{fixed ? point : way(point), bulge, from.ring, from.sawn, from.joint};
            };
            const auto sampled = [&] {
                const float3 end = point_at(next);
                const float sweep = curve_side_turn(start.z);
                const float bulge = metal::tan(0.25F * sweep / float(count));
                const Outline_side arc = start.z != 0.0F ? outline_side(start, end.xy, start.xy, index) : Outline_side{};
                const bool bows = !fixed && by.bow > 0.0F && from.sawn == 0U;
                const float3 source = bows ? stated_at(index) : float3(0.0F);
                const float2 beyond = bows ? stated_at(next).xy : float2(0.0F);
                const auto sample = [&](const uint part) {
                    const float share = float(part) / float(count);
                    const float2 point = start.z == 0.0F ? metal::mix(start.xy, end.xy, share) : start.xy + (rotation(sweep * share) * arc.normal - arc.normal) / arc.bend;
                    const auto bowed = [&] {
                        const Outline_side own = outline_side(source, beyond, point, index);
                        const auto closer = [&](const uint, const float2 guess) { return point - own.normal * (own.level + setback(own, guess)); };
                        return fold(Steps<4U>(), point, closer);
                    };
                    write(part, part != 0U && bows ? bowed() : point, bulge);
                };
                each(Steps<field_rows_limit>(count), sample);
            };
            count == 1U ? write(0U, start.xy, start.z) : sampled();
            return written + count;
        };
        const uint count = fold(Steps<most_unit_corners>(unit.corner_count), 0U, side);
        const float2 size = 2.0F * pose.extent(frame, change) * safe_div(float2(unit.size), float2(seat.size));
        placed[number] =
            with<&material_set_unit::middle, &material_set_unit::along, &material_set_unit::size, &material_set_unit::first_corner, &material_set_unit::corner_count, &material_set_unit::projection>(
                unit, packed_float2(way(0.0F)), packed_float2(safe_normalize(wall * pose.turned * frame.axis)), packed_float2(size), seat.first, count, unit.projection + pose.proud);
    };
    unit.address[2] == material_leaf_line ? copy_line() : place_unit();
}
