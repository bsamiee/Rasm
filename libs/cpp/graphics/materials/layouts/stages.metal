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

MEANING("Line the units around a zone are cut to, clockwise as an opening is: the back of its rings, then the jambs or the soffit") struct Zone_line {
    Zone_rings rings;
    float gap MEANING("Half the joint the units keep from it");

    auto count() const -> uint {
        const uint sides = rings.zone.sides();
        return 2U * sides + (rings.zone.closed != 0U ? 0U : rings.zone.jamb > 0.0F ? 4U : sides + 1U);
    }

    auto corner(const uint index) const -> float3 {
        const material_zone zone = rings.zone;
        const uint sides = zone.sides();
        const bool open = zone.closed == 0U;
        const auto run = [&](const uint side) { return curve_side_length(zone.corner(side + 1U).xy - zone.corner(side).xy, zone.corner(side).z); };
        const auto back = [&](const uint next) {
            const uint side = next / 2U;
            const float share = float(next % 2U);
            const float length = run(side);
            const float past = open && next == 0U ? -gap : open && next + 1U == 2U * sides ? gap : 0.0F;
            const float before = fold(Steps<field_rows_limit>(side), 0.0F, [&](const uint passed, const float held) { return held + run(passed); });
            const Curve_station at = zone.along_side(side, share + past / length);
            const float2 outward = zone.along_side((side + 1U) % sides, 0.0F).outward;
            const float kink = metal::precise::atan2(wedge(at.outward, outward), metal::dot(at.outward, outward));
            const bool ends = open && side + 1U == sides;
            const float bulge = next % 2U == 0U ? zone.corner(side).z : ends ? 0.0F : metal::tan(0.25F * kink);
            return float3(at.place + at.outward * (rings.built(zone.rings.count, before + share * length) + gap), bulge);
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

struct Zone_lines {
    material_zone_rows shared;
    material_zone_rows own;
    float2 start;
    float2 pitch;
    float2 period;
    float gap;

    auto count() const -> uint { return shared.count + own.count; }

    auto zone(const uint index, const float2 near) const -> material_zone {
        const auto moved = [&] {
            const material_zone homed = shared.first[index].homed(near - start, period, pitch);
            return with<&material_zone::place>(homed, metal::packed_float2(float2(homed.place) + start));
        };
        return index < shared.count ? moved() : own.first[index - shared.count];
    }

    auto line(const uint index, const float2 middle, const float reach) const -> Zone_line {
        const Zone_cut cut = zone(index, middle).cut({float3(middle, 0.0F), float3(0.0F), float3(0.0F)}, pitch);
        return {cut.rings, metal::min(cut.band.value, cut.aperture.value) < reach ? gap : -1.0F};
    }
};

struct Unit_rows {
    device metal::atomic_uint* totals;
    device material_set_unit* units;
    device material_set_corner* corners;
    Zone_lines zones;

    template <typename Corner>
    auto trimmed(const constant material_unit_search& search, const packed_float3 stock, const Listed_unit unit, const uint count, const Corner corner) const -> void {
        struct Cut {
            uint corners;
            float3 found;
        };

        const auto lined = [&](const uint wanted) {
            return fold(Steps<field_rows_limit>(zones.count()), Cut{0U, float3(0.0F)}, [&](const uint index, const Cut held) {
                const Zone_line line = zones.line(index, unit.middle, 0.5F * metal::length(unit.size) + zones.gap);
                const uint own = line.gap < 0.0F ? 0U : line.count();
                const bool here = wanted >= held.corners && wanted - held.corners < own;
                return Cut{held.corners + own, here ? line.corner(wanted - held.corners) : held.found};
            });
        };
        const auto line_of = [&](const uint wanted) {
            return fold(Steps<field_rows_limit>(zones.count()), uint2(0U), [&](const uint index, const uint2 held) {
                const Zone_line line = zones.line(index, unit.middle, 0.5F * metal::length(unit.size) + zones.gap);
                const uint next = held.x + (line.gap < 0.0F ? 0U : line.count());
                return uint2(next, wanted >= next ? index + 1U : held.y);
            }).y;
        };
        const auto corner_or_cut = [&](const uint index) {
            const auto cut = [&] {
                const float3 found = lined(index - count).found;
                return material_set_corner{found.xy, found.z, ushort(material_corner_trimming + 1U + line_of(index - count)), 0U, 0U};
            };
            return index < count ? corner(index) : cut();
        };
        write(search, stock, unit, count + (zones.count() > 0U ? lined(0U).corners : 0U), corner_or_cut);
    }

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
            each(Steps<field_rows_limit>(count), [&](const uint index) { corners[first + index] = corner(index); });
        };
        metal::all(uint2(at, first + count - 1U) < uint2(search.unit_capacity, search.corner_capacity)) ? store() : void();
    }

    template <typename Placed>
    auto write(const constant material_unit_search& search, const packed_float3 stock, const Listed_unit unit, const float4 piece, const float4 whole, const uint4 joints, const Placed placed) const
        -> void {
        const bool4 sawn(piece.xy > whole.xy, piece.zw < whole.zw);
        trimmed(search, stock, unit, 4U, [&](const uint index) {
            const bool2 beyond(index == 1U || index == 2U, index > 1U);
            const uint4 sides(1U, 2U, 3U, 0U);
            return material_set_corner{placed(metal::select(piece.xy, piece.zw, beyond)), 0.0F, 0U, uchar(sawn[sides[index]]), uchar(metal::min(joints[sides[index]], 255U))};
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
    const Unit_module grid = laid.module(period);
    const Set_out_wall set = laid.set_out(wall, grid.bond);
    const bool turned = laid.angle != 0.0F;
    const float3 start(laid.start(wall), 0.0F);
    const float3 from = turned ? float3(0.0F) : start;
    const auto placed = [&](const float2 place) { return turned ? start.xy + grid.tile.laid * place : place; };
    const auto seen = [&](const float3 held) { return float2(held[frame.lanes.x], held[frame.lanes.y]); };
    const auto cornered = [&](const float2 squares) {
        float3 place = float3(search.low) - start;
        place[frame.lanes.x] += squares.x * frame.cell.x;
        place[frame.lanes.y] += squares.y * frame.cell.y;
        return place;
    };
    const auto visited = [&](const uint held, const Unit_place unit) __attribute__((always_inline)) {
        const auto boxed = [&](const Unit_box box) { return float4(seen(float3(box.low) + from), seen(float3(box.high) + from)); };
        const float4 piece = boxed(unit.piece);
        const float4 whole = boxed(unit.whole);
        const bool solid = metal::all(piece.zw > piece.xy) && metal::all(metal::isfinite(whole.zw - whole.xy)) && row_at(laid.bond.kinds, unit.kind).vacancy == material_vacancy_none;
        const auto listed = [&] {
            const uint inward = 3U - search.across - search.up;
            const float2 face = whole.zw - whole.xy;
            const bool level = face.x >= face.y;
            const bool homes = turned && metal::any(grid.tile.period > 0.0F);
            const Unit_place home = homes ? with<&Unit_place::address>(unit, set.at(float3(grid.tile.homed(0.5F * (whole.xy + whole.zw)), 0.0F)).address) : unit;
            const Unit_draw drawn = laid.drawn(home, wall, object, 0U, grid.tile.period);
            const float2 along = level ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F);
            rows.write(search,
                laid.sides(unit.size),
                {placed(0.5F * (whole.xy + whole.zw)),
                    turned ? safe_normalize(grid.tile.laid * along) : along,
                    level ? face : face.yx,
                    drawn.element,
                    row_at(laid.bond.kinds, unit.kind).name,
                    drawn.lot,
                    int3(home.address),
                    unit.projection,
                    unit.whole.high[inward] - unit.whole.low[inward],
                    unit.piece.high[inward] - unit.piece.low[inward],
                    drawn.standing},
                piece,
                whole,
                uint4(unit.low_joints[frame.lanes.x], unit.low_joints[frame.lanes.y], unit.high_joints[frame.lanes.x], unit.high_joints[frame.lanes.y]),
                placed);
        };
        return (solid && frame.holds(placed(stands_in(whole, piece))) ? listed() : void(), held + 1U);
    };
    const auto aslant = [&](const float side) {
        const float2 middle = grid.tile.stated * (frame.low + (float2(frame.square) + 0.5F) * frame.cell - start.xy);
        const float2 reach = 0.5F * (metal::abs(grid.tile.stated[0]) * frame.cell.x + metal::abs(grid.tile.stated[1]) * frame.cell.y);
        return float3(middle + side * reach, 0.0F);
    };
    const float2 square(frame.square);
    set.swept(turned ? aslant(-1.0F) : cornered(square), turned ? aslant(1.0F) : cornered(square + 1.0F), frame.lanes, 0U, visited);
}

MEANING("Corners of an outline with half of each joint taken off its sides") template <typename Corner>
[[gnu::always_inline]] static inline auto inset_corners(const Corner corner, const uint count, const float2 joint) {
    return [=](const uint index) {
        const auto inset = [&](const uint at) {
            const float3 before = corner(at + count - 1U);
            const float3 own = corner(at);
            const float3 after = corner(at + 1U);
            const auto nearer = [&](const uint, const float2 point) {
                const Outline_side in = outline_side(before, own.xy, point, 0U);
                const Outline_side out = outline_side(own, after.xy, point, 0U);
                const auto left = [&](const Outline_side side) { return side.level + 0.5F * metal::length(side.normal * joint); };
                const float area = wedge(in.normal, out.normal);
                const float2 step = (left(in) * float2(out.normal.y, -out.normal.x) - left(out) * float2(in.normal.y, -in.normal.x)) * safe_div(1.0F, area);
                return point - (metal::abs(area) > 0x1p-10F ? step : 0.5F * (left(in) * in.normal + left(out) * out.normal));
            };
            return fold(Steps<4U>(), own.xy, nearer);
        };
        const float2 from = inset(index);
        const float bulge = corner(index).z;
        const auto bent = [&] {
            const float radius = 1.0F / metal::abs(outline_side(corner(index), corner(index + 1U).xy, from, 0U).bend);
            return metal::copysign(metal::tan(0.5F * metal::asin(metal::min(0.5F * metal::distance(inset(index + 1U), from) / radius, 1.0F))), bulge);
        };
        return float3(from, bulge != 0.0F ? bent() : 0.0F);
    };
}

[[gnu::always_inline]] static inline auto outlines_listed(const material_units laid,
    const material_unit_object wall,
    const uint object,
    const Pattern_period period,
    const constant material_unit_search& search,
    const Search_frame frame,
    const Unit_rows rows) -> void {
    const float2 start = laid.start(wall);
    const Unit_module grid = laid.module(period);
    const float2 middle = frame.low + (float2(frame.square) + 0.5F) * frame.cell - start;
    const Surface_location seen{float3(grid.tile.stated * middle, 0.0F), float3(0.0F), float3(0.0F)};
    const Unit_layout<Unit_distortion> layout{laid, grid, wall, seen, int2(0, 1), seen, 0.0F, {}, {}, object, 0U, start};
    const auto visited = [&](const uint held, const auto unit) __attribute__((always_inline)) {
        const Unit_frame framed = layout.fitted(unit);
        const float2 center = start + grid.tile.laid * framed.middle;
        const uint count = unit.outline.count();
        const auto listed = [&] {
            const auto corner = [&](const uint index) {
                const float3 own = unit.corner(index % count);
                return float3(layout.departed(own.xy), own.z);
            };
            const auto inset = inset_corners(corner, count, laid.joint);
            const auto finished = [&](const uint index) {
                const float3 found = inset(index);
                return material_set_corner{start + grid.tile.laid * found.xy, found.z, 0U, 0U, 0U};
            };
            const material_unit_kind kind = row_at(laid.bond.kinds, unit.outline.row.kind);
            const Unit_place place = unit.unit(0U);
            const Unit_draw drawn = laid.drawn(place, wall, object, 0U, grid.tile.period);
            const float2 scale(metal::length(grid.tile.laid[0]), metal::length(grid.tile.laid[1]));
            rows.trimmed(search,
                float3(0.0F),
                {center,
                    safe_normalize(grid.tile.laid * framed.axis),
                    2.0F * framed.half_extent * scale,
                    drawn.element,
                    kind.name,
                    drawn.lot,
                    int3(place.address),
                    kind.projection,
                    laid.sides().z,
                    laid.sides().z,
                    drawn.standing},
                count,
                finished);
        };
        const auto ringed = [&] {
            const float2 foot = unit.place(unit.outline.place(float4(unit.outline.row.foot)));
            const auto farther = [&](const uint index, const float farthest) { return metal::max(farthest, metal::distance(unit.corner(index).xy, foot)); };
            const float width = unit.outline.row.ring * grid.pitch.x;
            const float farthest = fold(Steps<field_rows_limit>(count), 0.0F, farther) + metal::length(unit.half_box);
            const material_unit_kind kind = row_at(laid.bond.kinds, unit.outline.row.kind);
            each(Steps<64U>(farthest / width + 1.0F), [&](const uint level) {
                const auto ring = layout.ring(unit, level);
                each(Steps<256U>(uint(ring.count)), [&](const uint index) {
                    const Unit_wedge wedge = ring.sett(int(index));
                    const Unit_place place = layout.sett(unit, level, int(index), ring.count);
                    const float2 half_extent = metal::max(wedge.half_extent - 0.5F * layout.parted(wedge.axis, laid.joint), finest_relief);
                    const float2 middle = start + grid.tile.laid * wedge.middle;
                    const auto written = [&] {
                        const Unit_draw drawn = laid.drawn(place, wall, object, 0U, grid.tile.period);
                        const float2 scale(metal::length(grid.tile.laid[0]), metal::length(grid.tile.laid[1]));
                        const auto finished = inset_corners([&](const uint corner) { return wedge.corners[corner % wedge.count]; }, wedge.count, laid.joint);
                        const auto edge = inset_corners([&](const uint corner) { return unit.corner(corner % count); }, count, laid.joint);
                        const auto corner = [&](const uint next) {
                            const float3 found = next < wedge.count ? finished(next) : edge(next - wedge.count);
                            return material_set_corner{start + grid.tile.laid * found.xy, found.z, ushort(next < wedge.count ? 0 : material_corner_trimming), 0U, 0U};
                        };
                        rows.trimmed(search,
                            float3(0.0F),
                            {middle, wedge.axis, 2.0F * half_extent * scale, drawn.element, kind.name, drawn.lot, int3(place.address), kind.projection, laid.sides().z, laid.sides().z, drawn.standing},
                            wedge.count + count,
                            corner);
                    };
                    metal::all(metal::abs(wedge.middle - framed.middle) <= unit.half_box + wedge.half_box) && frame.holds(middle) ? written() : void();
                });
            });
        };
        const bool solid = row_at(laid.bond.kinds, unit.outline.row.kind).vacancy == material_vacancy_none;
        const bool rings = unit.outline.row.ring > 0.0F;
        return (solid && rings ? ringed() : solid && frame.holds(center) ? listed() : void(), held + 1U);
    };
    layout.outlines(middle, metal::length(frame.cell), 0U, visited);
}

[[gnu::always_inline]] static inline auto zones_listed(
    const material_units laid, const material_unit_object wall, const uint object, const constant material_unit_search& search, const Search_frame frame, const Unit_rows rows) -> void {
    const float2 middle = frame.low + (float2(frame.square) + 0.5F) * frame.cell;
    each(Steps<field_rows_limit>(frame.lanes.x == 0 && frame.lanes.y == 1 ? rows.zones.count() : 0U), [&](const uint index) {
        const material_zone zone = rows.zones.zone(index, middle);
        const Zone_cut cut = zone.cut({float3(middle, 0.0F), float3(0.0F), float3(0.0F)}, rows.zones.pitch);
        const Unit_layout<Unit_distortion>::Laid_zone set{cut.rings, index};
        const auto listed = [&](const uint ring) {
            const material_ring own = zone.rings.first[ring];
            const uint count = cut.rings.voussoirs(ring, cut.at.turned);
            const float2 joint(laid.bond.between(own.joint, laid.joint).width);
            each(Steps<4096U>(count), [&](const uint voussoir) {
                const Unit_wedge wedge = set.voussoir(ring, voussoir, count, metal::float2x2(1.0F));
                const auto written = [&] {
                    const Unit_place place{.address = set.address(ring, voussoir, count)};
                    const Unit_draw drawn = laid.drawn(place, wall, object, 0U, rows.zones.period);
                    const float2 half_extent = metal::max(wedge.half_extent - 0.5F * joint, finest_relief);
                    const auto finished = inset_corners([&](const uint corner) { return wedge.corners[corner % wedge.count]; }, wedge.count, joint);
                    const auto corner = [&](const uint at) {
                        const float3 found = finished(at);
                        return material_set_corner{found.xy, found.z, 0U, 0U, uchar(metal::min(own.joint, 255U))};
                    };
                    rows.write(search,
                        float3(0.0F),
                        {wedge.middle, wedge.axis, 2.0F * half_extent, drawn.element, own.kind, drawn.lot, int3(place.address), 0.0F, laid.sides().z, laid.sides().z, drawn.standing},
                        wedge.count,
                        corner);
                };
                frame.holds(wedge.middle) ? written() : void();
            });
        };
        each(Steps<field_rows_limit>(zone.rings.count), listed);
    });
}

[[gnu::always_inline]] static inline auto listing_of(const material_units laid, const material_unit_object wall) -> material_unit_listing {
    const bool2 ended = float3(wall.high).xy > float3(wall.low).xy;
    const auto rounded = [&](const uint index, const bool found) { return found || laid.bond.tiling.outlines.first[index].ring > 0.0F; };
    const bool rounds = fold(Steps<field_rows_limit>(laid.bond.tiling.outlines.count), false, rounded);
    const bool aslant = laid.angle != 0.0F || !laid.coursed();
    const auto enclosing = [](const material_zone_rows zones) {
        return fold(Steps<field_rows_limit>(zones.count), false, [&](const uint index, const bool found) { return found || (zones.first[index].closed != 0U && zones.first[index].jamb <= 0.0F); });
    };
    const bool zoned = laid.zones.count + wall.zones.count > 0U;
    const bool loose = wall.edges.count > 0U || zoned || (aslant && metal::any(ended)) || (!laid.coursed() && rounds);
    return !laid.divided()                                  ? material_unit_listing_undivided
           : enclosing(laid.zones) || enclosing(wall.zones) ? material_unit_listing_enclosed
           : loose                                          ? material_unit_listing_loose
                                                            : material_unit_listing_whole;
}

[[gnu::always_inline]] static inline auto repeat_of(const material_units laid) -> float2 {
    constexpr float near = 0x1p-10F;
    constexpr uint most = 64U;
    const auto unlike = [&](const float share, const uint times) { return metal::abs(float(times) * share - metal::rint(float(times) * share)) >= near; };
    const Pattern_steps steps = laid.steps();
    const float2 up(steps.up);
    const float along = metal::abs(steps.along.x);
    const uint times = fold(Steps<most>(), 1U, [](const uint, const uint held) { return held + 1U; }, [&](const uint held) { return unlike(safe_div(up.x, along), held); });
    const float2 repeat = steps.along.y == 0.0F && laid.angle == 0.0F ? float2(along, metal::abs(up.y) * float(times)) : float2(0.0F);
    return metal::select(float2(0.0F), repeat, repeat < float(most) * laid.pitch());
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

MATERIAL_STAGE(material_units, &material_units::bond, &material_units::zones, &material_units::crown);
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
    const auto reached = [&](const uint index, const float held) {
        const float4 box = Tile_outline{laid.bond.tiling.outlines.first[index], laid.pitch()}.box();
        return metal::max3(held, box.z - box.x, box.w - box.y);
    };
    const float outlined = fold(Steps<field_rows_limit>(laid.bond.tiling.outlines.count), 0.0F, reached) + metal::max(laid.joint.x, laid.joint.y);
    const float3 largest(laid.coursed() ? side : outlined);
    measure = material_unit_measure{
        listing_of(laid, wall),
        float3(laid.pitch(), laid.sides().z),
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
    device material_set_corner* corners [[buffer(5)]]) {
    const material_units laid = stated;
    const material_unit_object wall = laid.owner(site.object);
    const Pattern_period period(float2(site.tile), site.stretch);
    const Search_frame frame = Search_frame::of(search, grid_position());
    const Unit_module grid = laid.module(period);
    const Unit_rows rows{totals, units, corners, {laid.zones, wall.zones, laid.start(wall), grid.pitch, grid.tile.period, 0.5F * laid.gaps().x}};
    const uint drawer = laid.named(site.object, 0U);
    laid.coursed() ? bond_listed(laid, wall, drawer, period, search, frame, rows) : outlines_listed(laid, wall, drawer, period, search, frame, rows);
    zones_listed(laid, wall, drawer, search, frame, rows);
}
