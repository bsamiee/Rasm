#pragma once

#include "data/parameters/vectors.h"
#include "graphics/materials/breakage/chipping.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

#include "bonds.h"
#include "matching.h"
#include "unit_list.h"
#include "zones.h"

#ifdef __METAL_VERSION__
#include "graphics/imaging/relief/domain.h"
#include "graphics/materials/loss.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(variation) material_tolerance {
    simd_float2 shift PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of a unit's place") USUAL(0.0F, 0.003F);
    simd_float2 size PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of a unit's length and height") USUAL(0.0F, 0.004F);
    simd_float2 lippage PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Maximum departure from the face plane at either end along each axis, limited by the joint") USUAL(0.0F, 0.0016F);
    float end_rise PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Maximum in-plane rise from center to end, limited by the space left in the joints") USUAL(0.0F, 0.0016F);
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of how far a unit stands proud") USUAL(0.0F, 0.005F);
    float bow PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Maximum lateral bow at midspan of the long arrises, zero at their ends") USUAL(0.0F, 0.0016F);
    float drift PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Maximum departure of a course across its bed joint, limited to a quarter of the joint") USUAL(0.0F, 0.0016F);
    float span PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between departures of a course, 0 for straight ones") USUAL(0.5F, 3.0F);
} material_tolerance;

typedef struct SUBJECT(form) material_edge_section {
    material_chipping chips;
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance from the edge at which the face starts to fall") USUAL(0.0F, 0.01F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Fall of the face at the edge") USUAL(0.0F, 0.01F);
    float fullness PARAMETER(parameter_unit_one, 0.1F, 64.0F, "Exponent of the section: 1 chamfered, 2 eased, more squarer, less coved");
    float corner PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Mean radius of a corner seen from the front, most staying tight and a few lost") USUAL(0.0F, 0.02F);
#ifdef __METAL_VERSION__
    auto fall(const Dual<2> across) const -> Dual<2>;
#endif
} material_edge_section;

typedef struct SUBJECT(form) material_crown {
    simd_float2 rise PARAMETER(parameter_unit_meter, -0.5F, 0.5F, "Rise of the middle of a unit over its sides, across its length and across its height, a trough below 0") USUAL(0.0F, 0.08F);
    float fullness PARAMETER(parameter_unit_one, 1.0F, 64.0F, "Exponent of that section: 1 a ridge, 2 round, more flatter") USUAL(1.5F, 6.0F);
    float share PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Width of a roll over the distance to the next, less leaving flats between");
    uint32_t rolls PARAMETER(parameter_unit_one, 0, 64, "Rolls side by side across the length of a unit, 0 for a flat face");
#ifdef __METAL_VERSION__
    auto raised(const Surface_location& within, const float2 half_extent, const Dual<2> edge, const float2 bow) const -> Dual<2>;
#endif
} material_crown;

typedef struct SUBJECT(form) material_unit_work {
    uint32_t kind WORD("Name of the kind of unit it shapes, as header, rubbed or voussoir");
    uint32_t reserved;
    simd_float2 lap PARAMETER(parameter_unit_radian, -0.5F, 0.5F, "Slope each of them leans at, its right end and its foot standing out over the next");
    material_tolerance tolerance MEANING("How far they lie from their places. The course follows the line of the layout");
    material_edge_section edge;
    material_crown crown MEANING("Shape of their face between its edges");
} material_unit_work;

ROWS(material_unit_work);

typedef struct SUBJECT(variation) material_gathering {
    packed_float2 pack PARAMETER(parameter_unit_meter,
        0.0F,
        100.0F,
        "Length along a course and height of courses that one pack lasts for, or all the open ones together, 0 where units were mixed one by one. A tile that holds fewer than three mixes them too")
        USUAL(0.0F, 3.0F);
    float likeness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Correlation of the units of one pack in their place in the batch, as in one part of a kiln");
    uint32_t open PARAMETER(parameter_unit_one, 0, 64, "Packs a layer takes units from at once, each unit from any of them, 0 for one after another. They run out together") USUAL(1, 6);
} material_gathering;

typedef struct material_bond_fit {
    packed_float3 pitch;
    float joint;
    packed_float2 period;
    packed_float2 closed;
    packed_float2 repeat;
    float course;
    float stretch;
} material_bond_fit;

typedef struct ROLE(finish, 1.0F) SUBJECT(pattern) material_units {
    simd_float2 size PARAMETER(
        parameter_unit_meter, 0.0F, 100.0F, "Length and height of a unit, which the bond counts, 0 for one undivided piece or for the units laid before, which take the lots stated here");
    simd_float2 joint PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width of the gap between units beside each other and between units above each other, where a joint of the bond states none")
        USUAL(0.0F, 0.02F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth of that gap where nothing fills it. A gap deeper than the breadth of its units runs through the wall, and nothing fills it")
        USUAL(0.002F, 0.05F);
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the pattern counterclockwise on its wall, an arch in it staying upright");
    float breadth PARAMETER(parameter_unit_meter,
        0.0F,
        100.0F,
        "Depth of a unit into its wall, 0 for half its length less a joint, as a header needs. Gaps as deep as a breadth stated here leave air behind the unit, so a hole goes through it");
    float margin PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Room a bond leaves at the edges of its wall, apart from its joints") USUAL(0.0F, 0.01F);
    material_bond bond MEANING("Courses, leaves, drawings or outlines the units are laid in, none for one undivided piece");
    material_zone_rows zones MEANING("Arches, medallions and openings laid into the pattern, which come round with it on a tile that holds them whole");

    material_tolerance tolerance;
    material_edge_section edge;
    uint32_t turns PARAMETER(parameter_unit_one, 0, 4, "Ways a unit fits its place, each as likely");
    material_crown crown MEANING("Shape of a face between its edges");
    simd_float2 lap PARAMETER(parameter_unit_radian, -0.5F, 0.5F, "Slope every unit leans at, its right end and its foot standing out over the next");
    material_unit_work_rows works
        MEANING("Work on single kinds, as rubbed headers beside rough stretchers. Tolerance, edge, crown and lean of such a kind are those of its row, and those above hold for all others");
    simd_float2 origin PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Place of the first unit, to the right and up");
    material_lot_rows lots MEANING("Lots the units come from, for every kind that names none of its own");
    material_gathering gathering MEANING("Packs the units came in, which the lots follow as far as each states");
    material_unit_object_rows objects SUPPLIED("What belongs to each object a bond lies on");
    packed_float3 cut PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Size of the raw block units are cut from, 0 leaving each where it lies");
    material_match match MEANING("How units beside each other in a course sat in that block. A brick or a stone of a ring always comes from a place of its own");
    uint32_t leaves PARAMETER(parameter_unit_one, 0, 1000000, "Units of one block along a course before the next block, 0 for all of them");
    float feed PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth in the block from one matched unit to the next, the saw's kerf included") USUAL(0.01F, 0.05F);
    float kerf PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Share of that depth the saw turned to dust. The two faces of one cut lie this far apart") USUAL(0.0F, 0.012F);
    uint32_t seed SEED("Draw of the units");
    material_bond_fit fit SUPPLIED("Pitch and closure of courses worked out once for the tile");
#ifdef __METAL_VERSION__
    template <typename Distort = struct Unit_distortion>
    auto laid(const Surface_state& held, const Distort distorted = {}) const -> Surface_state;

    auto coursed() const -> bool { return bond.tiling.outlines.count == 0U && !material_interlocking(bond.tiling) && bond.divisions.count > 0U; }

    MEANING("What a unit of that kind is worked to, by its own row or by what is stated for all") template <auto Own, auto All>
    auto worked(const uint kind) const {
        const uint row = row_named<&material_unit_work::kind>(works, kind);
        const auto own = [&] { return works.first[row].*Own; };
        const auto all = [&] { return this->*All; };
        return row < works.count ? own() : all();
    }

    MEANING("Meters an outline strays from its place at most, that of the kind which strays farthest") auto straying() const -> float {
        const auto strayed = [](const material_tolerance by) { return farthest_deviation * (metal::length(by.shift) + metal::length(by.size)) + by.end_rise + by.bow; };
        return tolerance.drift
               + fold(Steps<field_rows_limit>(works.count), strayed(tolerance), [&](const uint index, const float held) { return metal::max(held, strayed(works.first[index].tolerance)); });
    }

    auto divided() const -> bool { return metal::all(size > 0.0F) && (coursed() || bond.tiling.outlines.count > 0U || material_interlocking(bond.tiling)); }

    auto gaps() const -> float2 { return fit.pitch.x > 0.0F ? float2(fit.joint) : coursed() ? float2(bond.between(1U, joint).width) : joint; }

    auto pitch() const -> float2 { return metal::max(size + gaps(), finest_relief); }

    MEANING("Height from a course to the next, by the joint between courses where the bond states one of its own") auto course() const -> float {
        const auto laid = [&](const uint index) {
            const material_division row = bond.divisions.first[index];
            return row.axis == material_axis_up && row.units.count > 0U && row.units.first[0].span[1] == 1.0F;
        };
        const uint row = row_where(bond.divisions, laid);
        return size.y + (row < bond.divisions.count ? bond.between(bond.divisions.first[row].joint, joint, 1).width : gaps().y);
    }

    auto widest() const -> float {
        const auto wider = [&](const uint index, const float held) {
            const material_joint_width own = bond.between(index + 1U, float2(metal::max(joint.x, joint.y)));
            return metal::max(held, own.width * metal::max(own.most, 1.0F));
        };
        return fold(Steps<field_rows_limit>(bond.joints.count), metal::max(joint.x, joint.y), wider);
    }

    auto sides(const uint entry = 0U) const -> float3 {
        return entry - 1U < bond.sizes.count ? float3(bond.sizes.first[entry - 1U].size) : float3(size, breadth > 0.0F ? breadth : 0.5F * (size.x - gaps().x));
    }

    auto owner(const uint object) const -> material_unit_object;

    auto start(const material_unit_object& wall) const -> float2;

    auto set_out(const struct Laid_panel& part) const -> struct Set_out_wall;

    auto batch(const material_lot_rows from, const uint kind, const uint element, const uint object, const float2 place, const float2 period) const -> struct Unit_draw;

    MEANING("The unit in view with a lot and a place in its batch drawn from the lots stated here") [[gnu::always_inline]] auto batched(const Surface_state& held) const -> Unit_identity;

    auto named(const uint object, const uint instance) const -> uint { return (object | instance) != 0U ? metal::max(hashed(int4(int(object), int(instance), 0, 0), seed).x, 1U) : 0U; }

    auto quoin(const int4 place, const material_unit_object& wall) const -> uint;

    [[gnu::noinline]] auto drawn(const struct Unit_place& unit, const material_unit_object& wall, const uint object, const uint instance, const struct Unit_module& grid, const float2 middle) const
        -> struct Unit_draw;

    auto steps() const -> shading_pattern_steps;

    auto spacings() const -> metal::array<shading_pattern_steps, 1> { return {{divided() ? steps() : shading_pattern_steps{}}}; }

    auto fitted(const Pattern_period period) const -> material_bond_fit;

    auto module(const Pattern_period period) const -> struct Unit_module;

    auto course_offset(const float2 middle, const float period, const float joint_width) const -> float {
        const auto offset = [&] {
            const int count = period > 0.0F ? int(metal::max(1.0F, metal::rint(period / tolerance.span))) : 0;
            const float along = middle.x / (count > 0 ? period / float(count) : tolerance.span);
            const int row = int(metal::rint(middle.y / finest_relief));
            const auto mark = [&](const int index) { return 2.0F * unit_draws(int4(wrapped_index(index, count), row, 0, 5), seed).x - 1.0F; };
            const int left = int(metal::floor(along));
            return metal::min(tolerance.drift, 0.25F * joint_width) * metal::mix(mark(left), mark(left + 1), metal::fract(along));
        };
        return tolerance.drift * tolerance.span > 0.0F && joint_width > 0.0F ? offset() : 0.0F;
    }

    MEANING("Brick of a ring, standing as proud as its kind and out of the lots of that") auto voussoir(
        const Placed_zone& zone, const uint index, const Zone_rings& rings, const uint ring, const uint number, const uint count, const uint brick) const -> struct Unit_place;

    MEANING("Section of the kind of that name") auto molding(const uint kind) const -> field_section { return row_at(bond.kinds, row_named<&material_unit_kind::name>(bond.kinds, kind) + 1U).section; }

    [[gnu::always_inline]] auto zone_at(const uint index, const material_unit_object& wall) const -> const device material_zone& {
        return index < zones.count ? zones.first[index] : wall.zones.first[index - zones.count];
    }

    auto zone(const uint index, const material_unit_object& wall, const float2 from, const float2 near, const struct Unit_module& grid) const -> Placed_zone;

    auto panel(const uint number, const material_unit_object& wall, const float2 near, const struct Unit_module& whole) const -> struct Laid_panel;
#endif
    STAGE
} material_units;

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Unit_module {
    float2 pitch;
    float2 course MEANING("Length of a unit and height of a course, each with its joint, which the rings of a zone count");
    float2 period MEANING("Sides after which the surface comes round, whether the pattern closes on them or not, 0 for an open one");
    Bond_module bond;
    Repeating_pattern pattern MEANING("Copies of the outlines, where outlines lay the units");
    Repeating_lattice tile;

    auto address(const float2 own) const -> int2 { return lattice_at(tile.homed(own) / (pitch * 0x1p-11F) + 0.5F).cell; }
};

struct Set_out_wall {
    Bond_module module;
    Unit_box edges MEANING("What the bond fills, counted from where it starts");
    Unit_box rows MEANING("Where its rows begin and end, infinite along an axis whose edges saw them");
    Bond_corners corners;
    Bond_lines lines;
    float3 line MEANING("Place the first unit counts from");
    uint zone MEANING("Zone its units are laid in, 0 for the wall itself");

    Bond_start first;

    auto inside(const float3 place) const -> float3 { return metal::clamp(place - line, float3(edges.low), float3(edges.high)); }

    auto address(const float2 place) const -> metal::packed_int3 { return module.at(inside(float3(place, 0.0F)), rows, corners, first, {}, lines).address; }

    template <typename State, typename Visit>
    [[gnu::always_inline]] auto swept(const float3 low, const float3 high, const int2 lanes, const State start, const Visit visit) const -> State {
        const float3 origin = inside(low);
        const material_division row = row_at(module.bond.divisions, first.inside);
        const auto initial = module.summed(lanes.x != 2 && lanes.y != 2 ? row.units : material_division_unit_rows{}, rows.through(int(row.axis), origin.z));
        const auto look = [&](const float3 place) __attribute__((always_inline)) { return module.at(place, rows, corners, first, initial, lines); };
        const auto placed = [&](const State& held, const Unit_place& found) __attribute__((always_inline)) {
            const auto moved = [&](const Unit_box box) { return Unit_box{float3(box.low) + line, float3(box.high) + line}; };
            const auto sawn = [&](const Unit_box box) { return moved(Unit_box{metal::max(float3(box.low), float3(edges.low)), metal::min(float3(box.high), float3(edges.high))}); };
            return visit(held, with<&Unit_place::whole, &Unit_place::piece, &Unit_place::nominal, &Unit_place::zone>(found, moved(found.whole), sawn(found.piece), sawn(found.nominal), zone));
        };
        return units_swept(origin, inside(high), lanes, start, look, placed);
    }
};

struct Laid_panel {
    Unit_module grid;
    material_unit_object wall MEANING("What bounds its courses, nothing where they were laid afresh inside a zone, which cuts them");
    float2 place MEANING("Where its own frame starts, from the first unit of the wall");
    uint zone MEANING("Number its units carry, another for each copy of a zone, 0 for the wall itself") = 0U;
    Bond_start first = {};
    float vault = 0.0F;

    static auto plan(const float2 point, const float radius) -> float2 {
        const float2 axis = radius > 0.0F ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F);
        const float along = metal::dot(axis, point);
        const float angle = metal::clamp(safe_div(along, radius), -0.25F * math_tau, 0.25F * math_tau);
        return metal::abs(radius) > 0.0F ? point + axis * (radius * metal::sin(angle) - along) : point;
    }

    auto unrolled(const Surface_location& point) const -> Surface_location {
        const auto bent = [&] {
            const float3 axis = vault > 0.0F ? float3(1.0F, 0.0F, 0.0F) : float3(0.0F, 1.0F, 0.0F);
            const Dual<2> along = point.along(axis);
            const float radius = metal::abs(vault);
            const Dual<2> part = min(max(along / radius, FLT_EPSILON - 1.0F), 1.0F - FLT_EPSILON);
            return point.moved(axis, radius * asin(part) - along);
        };
        return metal::abs(vault) > 0.0F ? bent() : point;
    }
};

struct Unit_draw {
    uint element MEANING("Identity the unit draws everything from");
    uint lot MEANING("Name of the lot it came from, 0 for none");
    float standing MEANING("Place within its batch from 0 to 1");
};

struct Unit_distortion {
    float2 strain MEANING("Share of its length and height the unit lost, below 0 where it grew") = 0.0F;
    float2 curvature MEANING("Bend per meter along and across its face, above 0 where the middle stands proud") = 0.0F;
    float soundness MEANING("Resistance of its edge to breaking, 1 as the layout states it") = 1.0F;

    auto operator()(const Unit_identity, const float3, const float2) const -> Unit_distortion { return *this; }

    static auto nonexpanding(const thread Unit_distortion& change) -> bool { return metal::all(change.strain >= 0.0F); }

    template <typename Source>
    static auto nonexpanding(const Source&) -> bool {
        return false;
    }
};

struct Unit_frame {
    float2 middle MEANING("Of the whole unit, in the frame the pattern is stated in");
    float2 half_extent MEANING("Half its length and height, joints taken off");
    float2 axis MEANING("Direction of its length");
    float2 joint MEANING("Width of its joints along and up");
    uint kind MEANING("Name of its kind");
};

struct Unit {
    Surface_unit laid;
    Dual<2> edge;
    Dual<2> face;
    Surface_location stock;
    float open;
};

struct Stone_joint {
    metal::array<float2, 4> ends MEANING("Ends of the four arriving joints, from the right counterclockwise. Two meetings of three stones, or a pinning between all four");
    bool pinned;

    static auto cut(const Unit_module& grid, const material_bond& bond, const int2 place, const uint seed, const float2 gap) -> Stone_joint {
        const int2 home = grid.tile.wrapped(place);
        const float4 draw = unit_draws(home, seed);
        const float4 spread = unit_draws(home, branch(seed, 1U));
        const float2 loose(bond.tiling.scatter);
        const float2 middle = (float2(place) + loose * (draw.xy - 0.5F)) * grid.pitch;
        const float2 room = loose * grid.pitch * 0.5F;
        const float2 width = room * (1.0F + spread.xy);
        const bool inserted = draw.z < bond.pinnings && metal::all(width > 2.0F * gap);
        const float2 along = 0.5F * width * float2(1.0F, spread.z - 0.5F);
        const float2 up = 0.5F * width * float2(spread.w - 0.5F, 1.0F);
        const float sense = draw.w < 0.5F ? -1.0F : 1.0F;
        const float2 split = 0.5F * width * float2(1.0F, sense);
        const float2 right = inserted ? along : split;
        const float2 top = inserted ? up : sense * split;
        return {{{middle + right, middle + top, middle - right, middle - top}}, inserted};
    }
};

struct Fitted_stone {
    metal::array<float2, 8> points;
    uint sides = 0U;

    auto corner(const uint index) const -> float3 { return float3(points[index % sides], 0.0F); }

    auto frame(const float2 gap, const uint kind) const -> Unit_frame {
        const float4 box =
            fold(Steps<8U>(sides), float4(points[0], points[0]), [&](const uint index, const float4 held) { return float4(metal::min(held.xy, points[index]), metal::max(held.zw, points[index])); });
        return {0.5F * (box.xy + box.zw), metal::max(0.5F * (box.zw - box.xy - gap), finest_relief), float2(1.0F, 0.0F), gap, kind};
    }

    [[gnu::noinline]] static auto cut(const Unit_module& grid, const material_bond& bond, const int2 cell, const uint seed, const float2 gap, const bool pinning) -> Fitted_stone {
        const auto joint = [&](const int2 place) { return Stone_joint::cut(grid, bond, place, seed, gap); };
        const auto packed = [&] {
            const Stone_joint center = joint(cell);
            return Fitted_stone{{{center.ends[0], center.ends[1], center.ends[2], center.ends[3]}}, center.pinned ? 4U : 0U};
        };
        const auto fitted = [&](const uint index, const Fitted_stone& held) {
            const Stone_joint node = joint(cell + int2(int(index == 1U || index == 2U), int(index >= 2U)));
            const float2 before = node.ends[(index + 1U) % 4U];
            const float2 after = node.ends[index];
            const uint last = held.sides + uint(metal::any(before != after));
            Fitted_stone next = held;
            next.points[held.sides] = before;
            next.points[last] = after;
            next.sides = last + 1U;
            return next;
        };
        return pinning ? packed() : fold(Steps<4U>(), Fitted_stone{}, fitted);
    }
};

struct Stone_bed {
    float2 left;
    float2 right;
    float2 meeting MEANING("Where the bed leaves the two head joints of the neighboring course");

    static auto laid(const Unit_module& grid, const material_tiling& tiling, const int2 cell, const uint seed, const bool upper) -> Stone_bed {
        const auto mark = [&](const int2 site) { return unit_draws(grid.tile.wrapped(site), seed); };
        const auto end = [&](const int2 site) {
            const float4 above = mark(site);
            const float4 below = mark(site - int2(0, 1));
            const float2 level = float2(mark(site - int2(1, 0)).y, mark(site + int2(1, 0)).y);
            const float rise = metal::mix(above.y, 0.25F * (level.x + level.y + 2.0F * above.y), tiling.coursing);
            const float2 heads = metal::mix(float2(above.x, below.x), float2(above.z, below.w), (1.0F - tiling.coursing) * 0.5F);
            return float3(
                (float(site.x) + (2.0F * heads - 1.0F) * tiling.scatter.x) * grid.pitch.x, (float(site.y) + (2.0F * rise - 1.0F) * tiling.scatter.y * (1.0F - tiling.coursing)) * grid.pitch.y);
        };
        const float3 a = end(cell);
        const float3 b = end(cell + int2(1, 0));
        return {float2(upper ? a.y : a.x, a.z), float2(upper ? b.y : b.x, b.z), float2(metal::max(a.x, a.y), metal::min(b.x, b.y))};
    }

    auto at(const float x) const -> float2 { return float2(x, metal::mix(left.y, right.y, metal::saturate(safe_div(x - meeting.x, meeting.y - meeting.x)))); }
};

struct Stone_stack {
    Stone_bed foot;
    Stone_bed head;
    float4 draw;
    uint courses;

    [[gnu::noinline]] static auto laid(const Unit_module& grid, const material_bond& bond, const int2 cell, const uint seed, const float2 gap) -> Stone_stack {
        const Stone_bed low = Stone_bed::laid(grid, bond.tiling, cell, seed, false);
        const Stone_bed high = Stone_bed::laid(grid, bond.tiling, cell + int2(0, 1), seed, true);
        const float height = metal::min(high.left.y - low.left.y, high.right.y - low.right.y);
        const float4 choices = unit_draws(grid.tile.wrapped(cell), branch(seed, 2U));
        const int row = wrapped_index(cell.y, grid.tile.rows());
        const float band = unit_draws(int2(0, row), branch(seed, 3U)).x;
        const float split = metal::mix(choices.x, band, bond.tiling.stray);
        const bool laid_in = split < bond.pinnings && height > 4.0F * gap.y;
        const bool thirds = choices.y < bond.pinnings && height > 6.0F * gap.y;
        return {low, high, choices, laid_in ? (thirds ? 3U : 2U) : 1U};
    }

    [[gnu::noinline]] auto cut(const uint index, const float2 gap) const -> Fitted_stone {
        const uint course = index / 2U;
        const auto bed = [&](const uint level) -> Stone_bed {
            const float t = (float(level) + 0.5F * (draw[level] - 0.5F)) / float(courses);
            const float2 left = metal::mix(foot.left, head.left, t);
            const float2 right = metal::mix(foot.right, head.right, t);
            return level == 0U ? foot : level == courses ? head : Stone_bed{left, right, float2(left.x, right.x)};
        };
        const Stone_bed low = bed(course);
        const Stone_bed high = bed(course + 1U);
        const float length = metal::min(low.right.x - low.left.x, high.right.x - high.left.x);
        const float height = metal::max(high.left.y - low.left.y, high.right.y - low.right.y);
        const bool paired = courses > 1U && length > metal::max(2.0F * height, 4.0F * gap.x);
        const bool second = index % 2U != 0U;
        const auto block = [&] {
            const float joint = 0.25F + 0.5F * draw[course + 1U];
            const auto span = [&](const Stone_bed& line) {
                const float seam = metal::mix(line.left.x, line.right.x, joint);
                return float2(second ? seam : line.left.x, paired && !second ? seam : line.right.x);
            };
            const float2 bottom = span(low);
            const float2 top = span(high);
            const auto added = [&](const uint step, const Fitted_stone& held) {
                const bool above = step >= 4U;
                const Stone_bed& line = above ? high : low;
                const float2 ends = above ? top : bottom;
                const uint part = above ? 7U - step : step;
                const float4 knots(ends.x, line.meeting, ends.y);
                const float x = knots[part];
                const bool between = ends.x < x && x < ends.y && line.left.y != line.right.y;
                Fitted_stone next = held;
                next.points[held.sides] = line.at(x);
                next.sides += uint(part == 0U || part == 3U || between);
                return next;
            };
            return fold(Steps<8U>(), Fitted_stone{}, added);
        };
        return !paired && second ? Fitted_stone{} : block();
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OUTLINES]

inline auto Surface_corner::rounded(const float mean) const -> Surface_corner { return with<&Surface_corner::radius>(*this, metal::max(radius, metal::min(draw * mean, limit))); }

inline auto Surface_corner::distance() const -> Dual<2> { return Outline_corner{across.field(), along.field(), tangent.field()}.rounded(radius); }

// --- [FACE_PROFILES]

static inline auto unit_coverage(const Dual<2> edge, const float blend = 0.0F) -> Dual<2> { return shape_coverage(edge, metal::sqrt(blend * blend + metal::max(edge.slope_variance(), 0.0F))); }

[[gnu::always_inline]] static inline auto broken_off(const Surface_state& held, const Chipped chip) -> Surface_state { return chip.marked(held).raised(-chip.loss); }

inline auto material_edge_section::fall(const Dual<2> across) const -> Dual<2> {
    struct Eased_shape {
        float fullness;

        auto ends() const -> float2 { return float2(0.0F, 1.0F); }

        auto operator()(const float x) const -> float3 {
            constexpr float upright = 0x1p-12F;
            const float place = metal::max(x, upright);
            const float gone = metal::powr(place, fullness);
            const float left = metal::max(1.0F - gone, upright) * place;
            const float level = metal::powr(metal::max(1.0F - gone, 0.0F), 1.0F / fullness);
            const float rate = level * gone / left;
            return float3(1.0F - level, rate, (fullness - 1.0F) * rate / left);
        }
    };

    const auto bevel = [&] { return Sampled_section<Eased_shape>{{metal::max(fullness, 0.1F)}}(1.0F + across / width); };
    return (depth > 0.0F && width > 0.0F ? bevel() : unit_coverage(-across)) * -depth;
}

inline auto material_crown::raised(const Surface_location& within, const float2 half_extent, const Dual<2> edge, const float2 bow) const -> Dual<2> {
    const bool domed = rolls == 1U && rise.x * rise.y > 0.0F;
    const bool2 rolled = bool2(!domed && rolls > 0U) && rise != 0.0F;
    const auto active = [&] {
        const Dual<2> inside = metal::any(rolled || bow != 0.0F) ? unit_coverage(edge) : Dual<2>();
        const auto arched = [&](const float height, const Dual<2> across, const uint count, const float exponent, const float width) {
            return repeated(crowned(exponent), 2.0F / width, -1.0F / width)((across * float(count) + float(count - 1U)) / width) * height * inside;
        };
        const auto along = [&](const int lane) {
            const Dual<2> across = rolled[lane] || bow[lane] != 0.0F ? plane_axis(within, lane == 0 ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F)) * (1.0F / half_extent[lane]) : Dual<2>();
            const Dual<2> crown = domed          ? crowned(fullness, true)((1.0F + edge / half_extent[lane]) / share) * (0.5F * rise[lane])
                                  : rolled[lane] ? arched(rise[lane], across, lane == 0 ? rolls : 1U, fullness, share)
                                                 : Dual<2>();
            return bow[lane] != 0.0F ? crown + arched(bow[lane], across, 1U, 2.0F, 1.0F) : crown;
        };
        return along(0) + along(1);
    };
    return domed || metal::any(rolled || bow != 0.0F) ? active() : Dual<2>();
}

// --- [SIDES]

MEANING("Side of a box that faces the eye, by the size of its normal along each axis: 0 its front, 1 an end, 2 its top or bottom") static inline auto side_in_view(const float3 normal) -> uint {
    return normal.x > metal::max(normal.y, normal.z) ? 1U : normal.y > normal.z ? 2U : 0U;
}

MEANING("Side of a unit that shows a face of a given length and height, whichever way it lies: 0 the laid face, 1 an end, 2 a bed") static inline auto side_made(const float3 sides, const float2 seen)
    -> uint {
    const auto ordered = [](const float2 pair) { return metal::log(float2(metal::min(pair.x, pair.y), metal::max(pair.x, pair.y))); };
    const auto missed = [&](const float2 pair) __attribute__((always_inline)) { return metal::length_squared(ordered(seen) - ordered(pair)); };
    const float3 by(missed(sides.xy), missed(sides.zy), missed(sides.xz));
    return by.x <= metal::min(by.y, by.z) ? 0U : by.y <= by.z ? 1U : 2U;
}

MEANING("Whether a place counted from the middle of a unit turned about its height lies on its laid face, before the arris, or on the end beyond it") static inline auto on_laid_side(
    const float turn, const float along, const float half_extent) -> bool {
    return along * metal::copysign(1.0F, turn) + half_extent * metal::cos(2.0F * turn) >= 0.0F;
}

// --- [LAYOUT]

template <typename Distort>
struct Unit_layout {
    struct Unit_pose {
        uint4 words;
        float3 slab;
        float facing;
        float2 shift;
        float2 growth;
        float2 lean;
        float proud;
        float bow;
        metal::float2x2 turned;

        static auto of(const material_tolerance by, const uint4 key, const Unit_frame frame, const float offset = 0.0F) -> Unit_pose {
            const uint4 further = pcg(key);
            const float4 set = normal_quantile(unit_draws(key));
            const float4 leant = unit_draws(further);
            const uint4 cut = pcg(further);
            const float4 taken = unit_draws(cut);
            const float2 slack = 0.5F * metal::max(frame.joint, 0.0F);
            const float2 shift = metal::clamp(set.xy * by.shift + float2(0.0F, offset), -slack, slack);
            const float2 left = slack - metal::abs(shift);
            const float2 growth = metal::min(0.5F * set.zw * by.size, left);
            const float2 free = left - metal::max(growth, 0.0F);
            const metal::float2x2 axes = rotation(frame.axis);
            const float2 extent = metal::max(spanned(axes, frame.half_extent) + growth, finest_relief);
            const float radius = metal::length(extent);
            const float2 across = metal::abs(axes[1]);
            const float2 limit = safe_div(free, across, float2(by.bow));
            const float bow = metal::min(by.bow, metal::min(limit.x, limit.y));
            const float2 room = metal::max(free - bow * across, 0.0F);
            const float rise = metal::min(by.end_rise, metal::min(room.x, room.y));
            const float2 lean = (2.0F * leant.yz - 1.0F) * metal::min(by.lippage, slack) / extent;
            return {
                key, taken.xyz, taken.w, shift, growth, lean, normal_quantile(leant.w) * by.thickness, (2.0F * unit_draws(pcg(cut)).w - 1.0F) * bow, rotation((2.0F * leant.x - 1.0F) * rise / radius)
            };
        }

        auto setback(const Unit_frame frame, const Unit_distortion distortion, const Dual_vector<2, 2>& normal, const Dual<2> along) const -> Dual<2> {
            const metal::float2x2 axes = rotation(frame.axis);
            const float2 lost = frame.half_extent * distortion.strain;
            const Dual<2> fraction = along / metal::max(frame.half_extent.x, finest_relief);
            const Dual<2> bent = bow * max(1.0F - fraction * fraction, 0.0F);
            const Dual<2> across = dot(normal, axes[1]);
            return across * bent + abs(dot(normal, axes[0])) * lost.x + abs(across) * lost.y - abs(normal[0]) * growth.x - abs(normal[1]) * growth.y;
        }

        auto extent(const Unit_frame frame, const Unit_distortion distortion) const -> float2 {
            const metal::float2x2 axes = rotation(frame.axis);
            const float2 added(metal::dot(metal::abs(axes[0]), growth), metal::dot(metal::abs(axes[1]), growth));
            return metal::max(frame.half_extent * (1.0F - distortion.strain) + added, finest_relief);
        }
    };

private:
    struct Unit_outline {
        Surface_corner corner;
        bool sawn MEANING("The nearest side was cut");
        uint side MEANING("Joint it meets its neighbor across") = 0U;
    };

    struct Unit_contact {
        float distance = FLT_MAX;
        Surface_corner corner;
        Unit_frame frame MEANING("On the face in view");
        Unit_frame laid MEANING("On the face of the wall");
        Unit_identity own;
        Unit_distortion distortion;
        float rise;
        float depth = INFINITY;
        float behind MEANING("Depth of what a cut left of it behind the face in view") = 0.0F;
        metal::packed_float3 sides MEANING("Length, height and depth it was made with, 0 for an outline, whose face is its laid one"){0.0F, 0.0F, 0.0F};
        float course MEANING("Height from its bed to the bed above");
        float turn = 0.0F;
        float mirrored = 1.0F;
        metal::packed_int3 address{0, 0, 0};
        metal::packed_uint2 joints MEANING("Joints that part it from the units beside and above it, on the wall"){0U, 0U};
        uint quarters = 0U;
        uint side = 0U;
        uint sawn = 0U;
        uint entry MEANING("Kind it is, by its place among those of the bond") = 0U;
        uint turned MEANING("End of its course where it belongs to the wall that meets this one, 1 the first and 2 the last") = 0U;
        metal::packed_float4 set_out
            MEANING("Low and high corner of its place with half of each joint, infinite where the wall ends and empty where its sides are not square to its courses"){0.0F, 0.0F, 0.0F, 0.0F};
        bool quoin MEANING("Laid at a corner, where both walls find it in its own frame alone") = false;
        float thickness MEANING("Of the ring it stands in, 0 for one outside a ring") = 0.0F;
        Dual<2> outward MEANING("Meters out from the middle of that ring, whose section follows its curve") = 0.0F;
    };

    struct Unit_pair {
        Unit_contact first;
        Unit_contact second;

        [[gnu::always_inline]] auto met(const Unit_contact& next) const -> Unit_pair {
            return next.distance < first.distance ? Unit_pair{next, first} : next.distance < second.distance ? Unit_pair{first, next} : *this;
        }
    };

public:
    Surface_location solid MEANING("Place in the frame the pattern is stated in, with its depth");
    Surface_location at MEANING("Place on that face");
    Unit_module grid;
    const material_units& units;
    int2 lanes MEANING("Axes of the face in view: along and up on the face of the wall, through and up on a return, along and through on its top");
    float2 start;
    Distort distorted;
    material_unit_object wall;
    float margin;
    uint object MEANING("Number its draws take in, of the object and the instance");
    uint instance;
    float vault = 0.0F;

    struct Projection {
        Unit_pose pose;
        Surface_location local;
    };

    struct Laid_units {
        Unit_pair pair;
        Dual<2> opening = INFINITY;
        Dual<2> trim MEANING("What cuts the units laid around it") = -INFINITY;

        template <typename Solid, typename Open>
        [[gnu::always_inline]] auto met(const material_vacancy vacancy, const Solid laid, const Open opened) const -> Laid_units {
            switch (vacancy) {
            case material_vacancy_none:
                return with<&Laid_units::pair>(*this, pair.met(laid()));
            case material_vacancy_joint:
                return *this;
            case material_vacancy_open:
                return with<&Laid_units::opening>(*this, min(opening, opened()));
            }
        }
    };

    static auto unit_corner(const Outline_corner& corner, const uint2 words, const float2 half_extent) -> Surface_corner {
        const float draw = -metal::log(unit_draws(pcg(uint3(words, corner.index))).x);
        return {corner.across, corner.along, corner.tangent, draw, metal::min(half_extent.x, half_extent.y) * float(corner.tangent.value > 0.0F), 0.0F, 1.0F};
    }

    template <typename Inset>
    static auto unit_box(const Surface_location& place, const float2 half_extent, const Inset inset, const uint2 words) -> Surface_corner {
        const bool2 beyond = place.point.xy >= 0.0F;
        const float2 side = metal::select(float2(-1.0F), float2(1.0F), beyond);
        const float2 across(side.x, 0.0F);
        const float2 up(0.0F, side.y);
        const Dual<2> x = plane_axis(place, across) + (inset(varying_direction(across, 0.0F)) - half_extent.x);
        const Dual<2> y = plane_axis(place, up) + (inset(varying_direction(up, 0.0F)) - half_extent.y);
        return unit_corner({max(x, y), x.value >= y.value ? y : x, 1.0F, uint(beyond.x) + 2U * uint(beyond.y)}, words, half_extent);
    }

    auto centered(const float2 middle) const -> float3 { return float3(start + grid.tile.laid * Laid_panel::plan(grid.tile.homed(middle), vault), 0.0F); }

    auto near(const float2 middle, const float2 half_box) const -> bool { return metal::all(metal::abs(at.point.xy - middle) <= half_box + margin); }

    static auto spanned(const metal::float2x2 frame, const float2 size) -> float2 { return metal::max(metal::abs(frame[0]) * size.x + metal::abs(frame[1]) * size.y, finest_relief); }

    static auto parted(const float2 axis, const float2 joint) -> float2 { return float2(metal::length(axis * joint), metal::length(float2(-axis.y, axis.x) * joint)); }

    [[gnu::always_inline]] auto projected(const uint element, const Unit_frame frame, const Surface_location& place) const -> Projection {
        const float offset = lanes.y == 1 ? units.course_offset(grid.tile.homed(frame.middle), grid.tile.period.x, frame.joint.y) : 0.0F;
        const Unit_pose pose = Unit_pose::of(units.worked<&material_unit_work::tolerance, &material_units::tolerance>(frame.kind), cell_words(element), frame, offset);
        return by_reference([&]() __attribute__((always_inline)) -> Projection {
            return {pose, turned_by(metal::transpose(pose.turned), place.shifted(float3(-frame.middle, 0.0F)).shifted(float3(-pose.shift, 0.0F)))};
        });
    }

    template <typename Outlined>
    [[gnu::always_inline]] auto contact(const Unit_place& unit, const Unit_frame frame, const float2 middle, const Dual<2> trim, const Outlined outlined) const -> Unit_contact {
        return by_reference([&]() __attribute__((always_inline)) -> Unit_contact {
            const float3 center = centered(middle);
            const Unit_draw drawn = units.drawn(unit, wall, object, instance, grid, center.xy);
            const uint place = metal::max(hashed(unit.name(), units.seed).x, 1U);
            const Unit_identity own{drawn.element, place, frame.kind, drawn.lot, drawn.standing};
            const Projection view = projected(own.element, frame, at);
            const Unit_distortion distortion = distorted(own, center, grid.period);
            const auto fired = [&](const Dual_vector<2, 2>& normal) { return view.pose.setback(frame, distortion, normal, plane_axis(view.local, frame.axis)); };
            const Unit_outline outline = outlined(view, fired);
            const Surface_corner corner = outline.corner.rounded(units.worked<&material_unit_work::edge, &material_units::edge>(frame.kind).corner);
            const float distance = corner.distance().value;
            const bool clipped = trim.value >= distance;
            return {
                .distance = metal::max(trim.value, distance),
                .corner = clipped ? Surface_corner{.across = trim} : corner,
                .frame = frame,
                .laid = frame,
                .own = own,
                .distortion = distortion,
                .rise = unit.projection,
                .depth = units.breadth > 0.0F ? units.breadth : INFINITY,
                .course = grid.pitch.y,
                .mirrored = wedge(grid.tile.laid[0], grid.tile.laid[1]) < 0.0F ? -1.0F : 1.0F,
                .address = int3(unit.address),
                .joints = uint2(outline.side),
                .quarters = unit.quarters,
                .side = outline.side,
                .sawn = uint(clipped || outline.sawn),
                .entry = unit.kind,
                .quoin = units.quoin(unit.name(), wall) != 0U
            };
        });
    }

    template <typename Corner>
    [[gnu::always_inline]] auto contact(const Unit_place& unit, const Unit_frame frame, const Dual<2> trim, const uint count, const Corner corner, const uint side = 0U) const -> Unit_contact {
        return by_reference([&]() __attribute__((always_inline)) -> Unit_contact {
            return contact(unit, frame, frame.middle, trim, [&](const Projection& view, const auto fired) __attribute__((always_inline)) {
                const auto inset = [&](const Dual_vector<2, 2> normal) { return 0.5F * length(normal * frame.joint) + fired(normal); };
                const Closed_outline outline = Closed_outline::traced(Steps<field_rows_limit>(count), corner, view.local.point.xy + frame.middle);
                return Unit_outline{unit_corner(outline.corner(view.local, count, inset), view.pose.words.xy, frame.half_extent), false, side};
            });
        });
    }

    [[gnu::always_inline]] auto contact(const Unit_place& unit, const uint kind, const Unit_wedge wedge, const float2 joint, const Dual<2> trim, const uint side = 0U) const -> Unit_contact {
        const float2 half_extent = metal::max(wedge.half_extent - 0.5F * parted(wedge.axis, joint), finest_relief);
        return contact(unit, {wedge.middle, half_extent, wedge.axis, joint, kind}, trim, wedge.count, [&](const uint index) { return wedge.corners[index]; }, side);
    }

    MEANING("Place in the frame of a quoin brick the other wall lays, whose end shows here") static auto turned_in(const Unit_contact& found, const Surface_location& square, const float2 half_extent)
        -> Surface_location {
        const float side = found.turned == 2U ? -1.0F : 1.0F;
        const metal::float3x3 around(float3(0.0F, 0.0F, -side), float3(0.0F, 1.0F, 0.0F), float3(side, 0.0F, 0.0F));
        return (around * square).shifted(float3(0.5F * side * found.sides.x, 0.0F, -half_extent.x));
    }

    [[gnu::always_inline]] auto finished(const Unit_contact& found) const -> Unit {
        return by_reference([&]() __attribute__((always_inline)) -> Unit {
            const Projection view = projected(found.own.element, found.laid, solid);
            const Unit_pose pose = view.pose;
            const Surface_location local = view.local;
            const float2 half_extent = found.laid.half_extent;
            const metal::float2x2 axes = rotation(found.laid.axis);
            const metal::float2x2 framed = metal::transpose(axes);
            const metal::float2x2 turn = rotation(math_tau * (metal::floor(pose.facing * float(units.turns)) / float(metal::max(units.turns, 1U)) + 0.25F * float(found.quarters)));
            const metal::float2x2 seated = turn * framed;
            const metal::float2x2 unseated = metal::transpose(seated);
            const Surface_location square = turned_by(framed, local);
            const Surface_location within = found.turned != 0U ? turned_by(turn, turned_in(found, square, half_extent)) : turned_by(seated, local);
            const Surface_location seat = (found.quoin ? within : within.shifted(float3(seated * grid.tile.homed(found.laid.middle), 0.0F))) * wall_axes;
            const float2 shut = 2.0F * found.frame.half_extent;
            const float2 taken = metal::saturate((shut - shut * found.distortion.strain) / (shut + parted(found.frame.axis, found.frame.joint)));
            const float2 solid_extent = pose.extent(found.laid, found.distortion);
            const float2 bow = 0.5F * found.distortion.curvature * solid_extent * solid_extent;
            const float2 span = square.span().xy * 0.5F / metal::max(half_extent, finest_relief);
            const float visible = frequency_clamp(metal::max(span.x, span.y));
            const float along = spanned(axes, half_extent).x;
            const Dual<2> arris = arris_fall(found.turn, plane_axis(local, float2(1.0F, 0.0F)), along);
            const Dual<2> leaned = plane_axis(local, units.worked<&material_unit_work::lap, &material_units::lap>(found.own.kind) * float2(1.0F, -1.0F) + pose.lean) + pose.proud - arris;
            const bool fronted = lanes.x == 0 && lanes.y == 1;
            const field_section molded = row_at(units.bond.kinds, found.entry).section;
            const bool ringed = found.thickness > 0.0F;
            const float tall = ringed ? found.thickness : 2.0F * spanned(axes, half_extent).y;
            const Dual<2> fallen = molded.stated() ? molded(ringed ? found.outward : plane_axis(local, float2(0.0F, 1.0F)), tall) : Dual<2>();
            const Dual<2> face = fronted ? plate_relief(leaned, visible) + found.rise + fallen : Dual<2>();
            const auto carved = [&] {
                const int deep = lanes.x == 2 ? 0 : 1;
                const float front = found.frame.middle[deep] - spanned(rotation(found.frame.axis), found.frame.half_extent)[deep];
                const Dual<2> past = -(fallen + found.rise) - abs(square.along(float3(0.0F, 0.0F, 1.0F)));
                return front <= finest_relief ? past * metal::rsqrt(metal::max(metal::length_squared(metric_relief(at, past).slope), 1.0F)) : Dual<2>(-INFINITY);
            };
            const Dual<2> gone = molded.stated() && !fronted && !ringed ? carved() : Dual<2>(-INFINITY);
            const float3 whole(2.0F * half_extent, found.depth);
            const uint facing = side_in_view(metal::abs(square.normal()));
            const float2 shown = facing == 0U ? whole.xy : facing == 1U ? whole.zy : whole.xz;
            const auto cut_open = [&]() __attribute__((always_inline)) {
                const auto inward = [&](const float2 axis) __attribute__((always_inline)) { return 0.5F * metal::dot(whole.xy, axis) - abs(plane_axis(square, axis)); };
                const Dual<2> back = abs(square.along(float3(0.0F, 0.0F, 1.0F))) + (fronted ? found.behind : 0.0F);
                return max(min(min(inward(float2(1.0F, 0.0F)), inward(float2(0.0F, 1.0F))), min(back, whole.z - back)), 0.0F);
            };
            const auto sawn = [&]() -> Surface_location {
                const bool matched =
                    units.match != material_match_random && units.match != material_match_continuous && metal::any(float3(units.cut) > 0.0F) && found.address[2] != material_leaf_voussoir;
                const auto drawn = [&] { return units.match == material_match_continuous ? seat : seat.shifted((pose.slab - 0.5F) * float3(units.cut)); };
                const auto paired = [&] {
                    const Matched_piece piece = Matched_piece::of(units.match, float2(int2(found.address[1], found.address[0])), units.leaves);
                    const float2 signs = piece.facing.yx;
                    const float side = piece.turned();
                    const float3 block = (unit_draws(int4(int2(piece.block), units.match == material_match_box ? 0 : found.address[1], 0), units.seed ^ object).xyz - 0.5F) * float3(units.cut);
                    const auto turned_over = [&](const float3 step) { return float3(signs * step.xy, side * step.z); };
                    return (within * wall_axes).mapped(turned_over, 1.0F).shifted(block + float3(0.0F, 0.0F, -piece.depth(units.feed, units.kerf, side)));
                };
                return matched ? paired() : drawn();
            };
            const bool opened = found.behind > finest_relief;
            const Dual<2> edge = max(found.corner.distance(), gone);
            const uint2 beside(row_at(units.bond.joints, found.joints[0]).name, row_at(units.bond.joints, found.joints[1]).name);
            const bool lying = metal::abs(unseated[0].x) >= metal::abs(unseated[0].y);
            const auto set_out = [&] {
                const auto past = [&](const int lane) {
                    const Dual<2> place = solid.along(float3(int3(0, 1, 2) == lanes[lane]));
                    return max(found.set_out[lane] - place, place - found.set_out[lane + 2]);
                };
                return max(past(0), past(1));
            };
            return {
                Surface_unit{
                    .own = found.own,
                    .within = within,
                    .half_extent = found.turned != 0U ? 0.5F * float3(found.sides.x, 2.0F * solid_extent.y, 2.0F * solid_extent.x) : float3(spanned(turn, solid_extent), 0.5F * found.depth),
                    .center = centered(found.laid.middle),
                    .along = float3(safe_normalize(grid.tile.laid * (pose.turned * unseated[0])), 0.0F),
                    .address = found.address,
                    .course = grid.tile.laid * float2(0.0F, found.course),
                    .set_out = found.set_out.z > found.set_out.x ? set_out() : Dual<2>(INFINITY),
                    .projection = found.rise,
                    .mirrored = found.mirrored,
                    .sawn = found.sawn,
                    .face = found.turn != 0.0F && facing == 0U                                             ? uint(!on_laid_side(found.turn, local.point.x, along))
                            : metal::all(float3(found.sides) > 0.0F) && metal::all(metal::isfinite(shown)) ? side_made(float3(found.sides), shown)
                                                                                                           : facing,
                    .joint = row_at(units.bond.joints, found.side).name,
                    .joints = metal::packed_uint4((lying ? beside.yx : beside).xyxy),
                    .broken = opened ? Dual<2>(1.0F) : Dual<2>(),
                    .break_depth = opened ? cut_open() : Dual<2>(),
                    .opening = -gone
                },
                edge,
                face + (fronted ? units.worked<&material_unit_work::crown, &material_units::crown>(found.own.kind).raised(square, half_extent, edge, bow) : Dual<2>()),
                sawn(),
                1.0F - taken.x * taken.y
            };
        });
    }

    [[gnu::always_inline]] auto clay(const Set_out_wall& set, const Unit_place& unit, const Dual<2> trim, const float second) const -> Unit_contact {
        return by_reference([&]() __attribute__((always_inline)) -> Unit_contact {
            const auto seen = [&](const float3 held) { return float2(held[lanes.x], held[lanes.y]); };
            const float3 low(unit.whole.low);
            const float3 high(unit.whole.high);
            const float3 piece_low(unit.piece.low);
            const float3 piece_high(unit.piece.high);
            const float3 gaps = float3(unit.nominal.high) - float3(unit.nominal.low) - piece_high + piece_low;
            const material_unit_kind kind = row_at(units.bond.kinds, unit.kind);
            const auto framed = [&](const float2 from, const float2 to, const float2 joint) {
                const float2 half_box = 0.5F * (to - from);
                const bool level = half_box.x >= half_box.y;
                return Unit_frame{0.5F * (from + to), level ? half_box : half_box.yx, level ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F), joint, kind.name};
            };
            const Unit_frame frame = framed(seen(low), seen(high), seen(gaps));
            const float2 half_box = 0.5F * (seen(high) - seen(low));
            const float4 piece(seen(piece_low) - frame.middle, seen(piece_high) - frame.middle);
            const auto distant = [&] {
                const float2 joint = metal::max(frame.joint, 0.0F);
                const float slope = safe_div(metal::min(0.5F * metal::abs(unit.taper), half_box.x), half_box.y);
                const float radius = metal::length(metal::max(metal::abs(piece.xy), metal::abs(piece.zw))) + joint.x + (1.0F + slope) * joint.y;
                return metal::distance(at.point.xy, frame.middle) - radius > metal::max(second, 0.0F) + Bond_module::slack;
            };
            const bool bounded = Unit_distortion::nonexpanding(distorted) && metal::all(half_box > 0.0F) && metal::all(piece.zw > piece.xy);
            const auto boxed = [&](const Projection& view, const auto fired) __attribute__((always_inline)) {
                const bool4 sawn(piece.xy > -half_box, piece.zw < half_box);
                const uint2 before(unit.low_joints[lanes.x], unit.low_joints[lanes.y]);
                const uint2 after(unit.high_joints[lanes.x], unit.high_joints[lanes.y]);
                const float2 left = 0.5F * (piece.zw - piece.xy);
                const Surface_location inside = view.local.shifted(float3(-0.5F * (piece.xy + piece.zw), 0.0F));
                const auto cut = [&](const float2 side) { return side.x != 0.0F ? sawn[side.x > 0.0F ? 2 : 0] : sawn[side.y > 0.0F ? 3 : 1]; };
                const auto inset = [&](const Dual_vector<2, 2> normal) __attribute__((always_inline)) { return cut(normal.value()) ? dot(normal, view.pose.shift) : fired(normal); };
                const bool tapered = lanes.x == 0 && lanes.y == 1 && metal::abs(unit.taper) > 0.0F;
                const auto point_at = [&](const uint index) { return float3(unit.corner(float4(-half_box, half_box), piece, bool2(index == 1U || index == 2U, index >= 2U)), 0.0F); };
                const Closed_outline outline = tapered ? Closed_outline::traced(Steps<4U>(), point_at, view.local.point.xy) : Closed_outline{};
                const float2 past = metal::abs(inside.point.xy) - left;
                const uint lane = uint(past.y > past.x);
                const uint side = tapered ? outline.first.index : lane + 2U * uint(inside.point[lane] >= 0.0F);
                const Surface_corner nearest = tapered ? unit_corner(outline.corner(view.local, 4U, inset), view.pose.words.xy, half_box) : unit_box(inside, left, inset, view.pose.words.xy);
                return Unit_outline{nearest, sawn[side], side < 2U ? before[side] : after[side - 2U]};
            };
            const auto measured = [&]() __attribute__((always_inline)) {
                const Unit_frame laid = framed(low.xy, high.xy, gaps.xy);
                const int through = 3 - lanes.x - lanes.y;
                const float middle = 0.5F * (low[through] + high[through]);
                const bool farther = through != 2 && solid.point[through] > middle;
                const float behind = farther ? high[through] - piece_high[through] : piece_low[through] - low[through];
                const float4 ruled_at(seen(metal::select(float3(-INFINITY), float3(unit.nominal.low), uint3(unit.low_joints) != 0U)),
                    seen(metal::select(float3(INFINITY), float3(unit.nominal.high), uint3(unit.high_joints) != 0U)));
                const auto parting = [&](const int lane) { return unit.low_joints[lane] != 0U ? unit.low_joints[lane] : unit.high_joints[lane]; };
                const bool turned = units.angle != 0.0F && metal::any(grid.tile.period > 0.0F);
                const Unit_place home = turned ? with<&Unit_place::address>(unit, set.address(grid.tile.homed(laid.middle))) : unit;
                return with<&Unit_contact::laid,
                    &Unit_contact::depth,
                    &Unit_contact::behind,
                    &Unit_contact::sides,
                    &Unit_contact::course,
                    &Unit_contact::turn,
                    &Unit_contact::joints,
                    &Unit_contact::turned,
                    &Unit_contact::set_out>(contact(home, frame, laid.middle, trim, boxed),
                    laid,
                    high.z - low.z,
                    behind,
                    metal::packed_float3(units.sides(unit.size)),
                    high.y - low.y + 2.0F * (unit.nominal.high[1] - unit.piece.high[1]),
                    kind.turn,
                    metal::packed_uint2(parting(0), parting(1)),
                    unit.turned,
                    metal::packed_float4(ruled_at));
            };
            return bounded && distant() ? Unit_contact{} : measured();
        });
    }

    [[gnu::always_inline]] auto courses(const Set_out_wall& set, const Dual<2> trim) const -> Laid_units {
        const auto seen = [&](const float3 held) { return float2(held[lanes.x], held[lanes.y]); };
        const auto met = [&](const Laid_units& held, const Unit_place& found) __attribute__((always_inline)) {
            return by_reference([&]() __attribute__((always_inline)) {
                const float3 reach = metal::abs(solid.point) + margin + float3(grid.pitch, grid.pitch.x);
                const auto supported = [&](const Unit_box box) {
                    const float3 low(box.low);
                    const float3 high(box.high);
                    return Unit_box{metal::select(-reach, low, metal::isfinite(low)), metal::select(reach, high, metal::isfinite(high))};
                };
                const Unit_place unit = with<&Unit_place::whole, &Unit_place::piece, &Unit_place::nominal>(found, supported(found.whole), supported(found.piece), supported(found.nominal));
                const auto opened = [&] {
                    const float2 low = seen(2.0F * float3(unit.nominal.low) - float3(unit.piece.low));
                    const float2 high = seen(2.0F * float3(unit.nominal.high) - float3(unit.piece.high));
                    const auto beyond = [&](const float2 axis) { return abs(plane_axis(at, axis) - 0.5F * metal::dot(low + high, axis)) - 0.5F * metal::dot(high - low, axis); };
                    return max(beyond(float2(1.0F, 0.0F)), beyond(float2(0.0F, 1.0F)));
                };
                return held.met(row_at(units.bond.kinds, unit.kind).vacancy, [&]() __attribute__((always_inline)) { return clay(set, unit, trim, held.pair.second.distance); }, opened);
            });
        };
        const auto window = [&](const float side) {
            float3 place = lanes.x == 0 && lanes.y == 1 ? float3(0.0F) : solid.point;
            place[lanes.x] = at.point.x + side * margin;
            place[lanes.y] = at.point.y + side * margin;
            return place;
        };
        return set.swept(window(-1.0F), window(1.0F), lanes, Laid_units{}, met);
    }

    auto departed(const float2 place) const -> float2 {
        const float2 most = float2(units.bond.tiling.scatter) * grid.pitch;
        const auto moved = [&] { return place + most * (2.0F * unit_draws(int4(grid.address(place), 0, 1), units.seed ^ object).xy - 1.0F); };
        return metal::any(most > 0.0F) ? moved() : place;
    }

    template <typename State, typename Visit>
    [[gnu::always_inline]] auto stones(const float2 reach, const State initial, const Visit visit) const -> State {
        const float2 span = 0.5F * grid.pitch + reach;
        const int2 first = int2(metal::floor((at.point.xy - span) / grid.pitch));
        const uint2 across = uint2(int2(metal::floor((at.point.xy + span) / grid.pitch)) - first + 1);
        const bool bedded = units.bond.tiling.coursing > 0.0F;
        const uint field = units.seed ^ object;
        const auto laid = [&](const uint number, const State& previous) __attribute__((always_inline)) {
            const int2 cell = first + int2(int(number % across.x), int(number / across.x));
            const Stone_stack stack = bedded ? Stone_stack::laid(grid, units.bond, cell, field, units.joint) : Stone_stack{};
            const uint pieces = bedded ? (stack.courses == 1U ? 1U : stack.courses * 2U) : units.bond.pinnings > 0.0F ? 2U : 1U;
            const auto fitted = [&](const uint piece, const State& held) __attribute__((always_inline)) {
                const Fitted_stone stone = bedded ? stack.cut(piece, units.joint) : Fitted_stone::cut(grid, units.bond, cell, field, units.joint, piece != 0U);
                const auto placed = [&]() __attribute__((always_inline)) {
                    const uint entry = metal::min(1U + uint(bedded ? stack.courses > 1U : piece != 0U), units.bond.kinds.count);
                    const material_unit_kind kind = row_at(units.bond.kinds, entry);
                    const Unit_place unit{.address = int3(grid.tile.wrapped(cell), int(piece)), .key = 0U, .kind = entry, .projection = kind.projection};
                    const Unit_frame frame = stone.frame(units.joint, kind.name);
                    const float2 outside = metal::abs(frame.middle - at.point.xy) - frame.half_extent;
                    return metal::all(outside <= reach + 0.5F * frame.joint) ? visit(held, unit, frame, stone, kind.vacancy) : held;
                };
                return stone.sides > 0U ? placed() : held;
            };
            return fold(Steps<6U>(pieces), previous, fitted);
        };
        return fold(Steps<field_rows_limit>(across.x * across.y), initial, laid);
    }

    struct Outline_copy {
        Tile_outline outline;
        Pattern_copy copy;
        metal::float2x2 stated;
        uint index;
        float2 middle MEANING("Center of the outline as stated");
        float2 half_box MEANING("Half extent of this copy in the pattern, including corner scatter");
        float2 slipped;

        auto place(const float2 own) const -> float2 { return stated * copy.placed(own) + slipped; }

        auto foot() const -> float2 { return place(outline.place(float4(outline.row.foot))); }

        auto corner(const uint number) const -> float3 {
            const float3 own = copy.outlined(outline.count(), [&](const uint next) { return outline.corner(next); })(number);
            return float3(stated * own.xy + slipped, own.z);
        }

        auto axis() const -> float2 {
            const auto side = [&](const uint next) { return place(outline.corner(next + 1U).xy) - place(outline.corner(next).xy); };
            const float2 first = side(0U);
            const float2 second = side(1U);
            return safe_normalize(outline.squared() && metal::length_squared(second) > metal::length_squared(first) ? second : first);
        }

        [[gnu::always_inline]] auto unit(const uint sett) const -> Unit_place {
            return {.address = int3(copy.step, int((copy.turn * 64U + index) * (1U << 18U) + sett)), .key = 0U, .kind = outline.row.kind, .inside = 0U};
        }
    };

    template <typename Room, typename State, typename Visit>
    [[gnu::always_inline]] auto outlines(const float2 place, const Room room, const State start_state, const Visit visit) const -> State {
        return by_reference([&]() __attribute__((always_inline)) -> State {
            const material_tiling tiling = units.bond.tiling;
            const float2 scatter = float2(tiling.scatter) * grid.pitch;
            return fold(Steps<field_rows_limit>(tiling.outlines.count), start_state, [&](const uint index, const State held) __attribute__((always_inline)) {
                const Tile_outline outline{tiling.outlines.first[index], grid.pitch};
                const float4 box = outline.box();
                const float2 middle = 0.5F * (box.xy + box.zw);
                const float2 half_box = 0.5F * (box.zw - box.xy);
                const float2 most = tiling.stray * grid.pitch.x * safe_normalize(outline.place(float4(tiling.along)));
                const auto visited = [&](const State before, const Pattern_copy copy) __attribute__((always_inline)) {
                    const float2 slipped = tiling.stray > 0.0F ? most * (2.0F * unit_draws(int4(copy.step.y, 0, 0, 6), units.seed ^ object).x - 1.0F) : float2(0.0F);
                    const float2 extent = spanned(grid.tile.stated * copy.axes, half_box) + scatter;
                    return visit(before, Outline_copy{outline, copy, grid.tile.stated, index, middle, extent, slipped});
                };
                return grid.pattern.copies(grid.pattern.figure(middle, half_box), place, room(outline.row) + scatter + metal::abs(most), held, visited);
            });
        });
    }

    [[gnu::always_inline]] auto panel(const Outline_copy& laid) const -> Laid_panel {
        return by_reference([&]() __attribute__((always_inline)) -> Laid_panel {
            const material_tile_outline row = laid.outline.row;
            const float2 direction = laid.outline.place(float4(row.along));
            const float2 along = metal::length_squared(direction) > 0.0F ? safe_normalize(laid.stated * (laid.copy.axes * direction)) : laid.axis();
            const metal::float2x2 axes = grid.tile.laid * metal::float2x2(along, laid.copy.mirrored * float2(-along.y, along.x));
            const Repeating_lattice frame{.stated = inverted(axes), .laid = axes, .period = 0.0F};
            const float3 size = units.sides(row.size);
            const Bond_module bond = units.bond.module(size, units.joint, {});
            const float2 place = grid.tile.laid * laid.foot();
            const uint zone = metal::max(laid.copy.key(laid.index, 0U).x, 1U);
            return {{bond.pitch.xy, grid.course, grid.period, bond, {}, frame}, {.high = packed_float3(0.0F, 0.0F, size.z)}, place, zone, {row.inside, row.size, row.kind}};
        });
    }

    auto fitted(const Outline_copy& laid) const -> Unit_frame {
        const float2 axis = laid.axis();
        const float2 half_extent = spanned(metal::transpose(rotation(axis)), laid.half_box) - 0.5F * parted(axis, units.joint);
        return {laid.place(laid.middle), metal::max(half_extent, finest_relief), axis, units.joint, row_at(units.bond.kinds, laid.outline.row.kind).name};
    }

    struct Sett_ring {
        float2 foot;
        float width;
        float inner;
        float from MEANING("Turn its first sett starts at");
        int count;

        auto sett(const int index) const -> Unit_wedge {
            const auto spoke = [&](const int side) { return Curve_station{foot, bearing(math_tau * (from + float(side) / float(count)))}; };
            return Unit_wedge::between(spoke(index + 1), spoke(index), inner, inner + width, -math_tau / float(count), metal::float2x2(1.0F));
        }
    };

    auto ring(const Outline_copy& laid, const uint level) const -> Sett_ring {
        const float width = laid.outline.row.ring * grid.pitch.x;
        const auto& row = laid.outline.row;
        const float from = row.setts.count > 0U ? row.turn / math_tau : unit_draws(int4(int3(laid.unit(4U * level * level).address), 4), units.seed ^ object).x;
        return {laid.foot(), width, float(level) * width, from, int(metal::rint(math_tau * (float(level) + 0.5F)))};
    }

    MEANING("A sett, numbered past the most the rings within its own can hold") [[gnu::always_inline]] auto sett(const Outline_copy& laid, const uint level, const int index, const int count) const
        -> Unit_place {
        const uint position = uint(wrapped_index(index, count));
        const Unit_place unit = laid.unit(4U * level * level + 1U + position);
        const auto runs = laid.outline.row.setts;
        const uint kind = fold(Steps<field_rows_limit>(runs.count), unit.kind, [&](const uint at_run, const uint before) {
            const material_sett run = runs.first[at_run];
            return run.ring == level && (run.count == 0U || (position + uint(count) - run.first % uint(count)) % uint(count) < run.count) ? run.kind : before;
        });
        return with<&Unit_place::kind, &Unit_place::projection>(unit, kind, row_at(units.bond.kinds, kind).projection);
    }

    static auto offset_rim(const Surface_location& place, const Dual<2> rim, const float2 joint, const float side = 1.0F) -> Dual<2> {
        return rim + (0.5F * side) * length(border_normal(place, rim) * joint);
    }

    template <uint Most, typename Corner>
    auto outline_rim(const uint count, const Corner corner, const float2 joint, const float side = -1.0F) const -> Dual<2> {
        return offset_rim(at, Closed_outline::traced(Steps<Most>(count), corner, at.point.xy).distance(at), joint, side);
    }

    auto aperture(const Unit_wedge& wedge, const float2 joint, const Dual<2> trim) const -> Dual<2> {
        return max(trim, outline_rim<4U>(wedge.count, [&](const uint index) { return wedge.corners[index]; }, joint));
    }

    [[gnu::always_inline]] auto rounds(const Laid_units& before, const Outline_copy& laid, const Dual<2> cover) const -> Laid_units {
        const float2 spoke = at.point.xy - laid.foot();
        const float distance = metal::length(spoke) / (laid.outline.row.ring * grid.pitch.x);
        const float turn = distance > 0.0F ? metal::precise::atan2(spoke.y, spoke.x) / math_tau : 0.0F;
        const auto met = [&](const uint visit, const Laid_units& held) __attribute__((always_inline)) {
            const int level = int(distance) + int(visit / 2U) * (metal::fract(distance) < 0.5F ? -1 : 1);
            const Sett_ring own = ring(laid, uint(metal::max(level, 0)));
            const float along = metal::fract(turn - own.from) * float(own.count);
            const int index = int(metal::floor(along)) + int(visit % 2U) * (metal::fract(along) < 0.5F ? -1 : 1);
            const auto found = [&]() __attribute__((always_inline)) {
                const Unit_place unit = sett(laid, uint(level), index, own.count);
                const material_unit_kind kind = row_at(units.bond.kinds, unit.kind);
                const Unit_wedge wedge = own.sett(index);
                return held.met(
                    kind.vacancy, [&]() __attribute__((always_inline)) { return contact(unit, kind.name, wedge, units.joint, cover); }, [&] { return aperture(wedge, units.joint, cover); });
            };
            return level >= 0 ? found() : held;
        };
        return cover.value < margin ? fold(Steps<4U>(), before, met) : before;
    }

    struct Tiling {
        Laid_units tiles;
        Outline_copy inside;
        Dual<2> rim = -INFINITY;
    };

    [[gnu::always_inline]] auto tiled(const Dual<2> trim) const -> Tiling {
        return by_reference([&]() __attribute__((always_inline)) -> Tiling {
            const auto met = [&](const Tiling& before, const Outline_copy& laid) __attribute__((always_inline)) -> Tiling {
                const Laid_units& held = before.tiles;
                const Unit_frame frame = fitted(laid);
                const material_unit_kind kind = row_at(units.bond.kinds, laid.outline.row.kind);
                const auto corner = [&](const uint index) {
                    const float3 own = laid.corner(index);
                    return float3(departed(own.xy), own.z);
                };
                const uint count = laid.outline.count();
                const auto whole = [&]() __attribute__((always_inline)) {
                    const Unit_place unit = with<&Unit_place::projection>(laid.unit(0U), kind.projection);
                    return with<&Unit_contact::mirrored>(contact(unit, frame, trim, count, corner), laid.copy.mirrored);
                };
                const auto divided = [&]() __attribute__((always_inline)) -> Tiling {
                    const Dual<2> rim = Closed_outline::traced(Steps<field_rows_limit>(count), corner, at.point.xy).distance(at);
                    return rim.value <= 0.0F ? Tiling{held, laid, offset_rim(at, rim, units.joint, 1.0F)} : before;
                };
                const bool occupied = kind.vacancy == material_vacancy_none;
                return occupied && laid.outline.row.inside - 1U < units.bond.divisions.count
                           ? divided()
                           : with<&Tiling::tiles>(before,
                                 occupied && laid.outline.row.ring > 0.0F ? rounds(held, laid, max(trim, outline_rim<field_rows_limit>(count, corner, units.joint, 1.0F)))
                                                                          : held.met(kind.vacancy, whole, [&] { return outline_rim<field_rows_limit>(count, corner, units.joint); }));
            };
            const auto fitted_piece =
                [&](const Laid_units& before, const Unit_place& unit, const Unit_frame frame, const Fitted_stone& stone, const material_vacancy vacancy) __attribute__((always_inline)) {
                    const auto corner = [&](const uint index) { return stone.corner(index); };
                    return before.met(
                        vacancy, [&]() __attribute__((always_inline)) { return contact(unit, frame, trim, stone.sides, corner); }, [&] { return outline_rim<8U>(stone.sides, corner, units.joint); });
                };
            const auto room = [&](const material_tile_outline&) { return float2(margin); };
            return material_interlocking(units.bond.tiling) ? Tiling{.tiles = stones(float2(margin), Laid_units{}, fitted_piece)} : outlines(grid.tile.laid * at.point.xy, room, Tiling{}, met);
        });
    }

    auto openness() const -> float {
        const material_tiling tiling = units.bond.tiling;
        const Tile_outline first{tiling.outlines.first[0], grid.pitch};
        const float repeat = metal::abs(wedge(first.place(float4(tiling.along)), first.place(float4(tiling.up))));
        const auto added = [&](const uint index, const float held) {
            const Tile_outline outline{tiling.outlines.first[index], grid.pitch};
            const float4 box = outline.box();
            const uint copies = grid.pattern.figure(0.5F * (box.xy + box.zw), 0.5F * (box.zw - box.xy)).moves;
            const bool laid = row_at(units.bond.kinds, outline.row.kind).vacancy == material_vacancy_none;
            return laid ? held + float(copies) * outline.solid(units.joint) : held;
        };
        return metal::saturate(1.0F - safe_div(fold(Steps<field_rows_limit>(tiling.outlines.count), 0.0F, added), repeat));
    }

    [[gnu::always_inline]] auto zoned(const Surface_location& place) const -> Laid_units {
        return by_reference([&]() __attribute__((always_inline)) -> Laid_units {
            const uint zones = units.zones.count + wall.zones.count;
            const auto met = [&](const uint visited, const Laid_units& held) __attribute__((always_inline)) {
                const uint index = zones - 1U - visited;
                const device material_zone& area = units.zone_at(index, wall);
                const auto laid_zone = [&]() __attribute__((always_inline)) -> Laid_units {
                    const Placed_zone own = units.zone(index, wall, start, place.point.xy, grid);
                    const material_zone zone = own.zone();
                    const Zone_cut cut = zone.cut(place, grid.course);
                    const Dual<2> stop = max(held.trim, cut.stop);
                    const Curve_place found = cut.at;
                    const Dual<2> inside = min(cut.band, cut.aperture);
                    const Dual<2> trim = offset_rim(place, -inside, units.gaps(), 1.0F);
                    const auto ringed = [&](const uint ring, const Laid_units& before) __attribute__((always_inline)) {
                        const auto heights = cut.rings.heights(ring);
                        const uint count = cut.rings.voussoirs(ring, found.turned, heights);
                        const float step = found.length / float(count);
                        const float2 joint(units.bond.between(zone.rings.first[ring].joint, units.joint).width);
                        const Dual<2> soffit = cut.rings.at(heights[0], found.along);
                        const Dual<2> back = cut.rings.at(heights[1], found.along);
                        const float share = safe_div(found.outward.value - soffit.value, back.value - soffit.value);
                        const int nearest = int(metal::clamp(metal::floor(found.along.value / step), 0.0F, float(count - 1U)));
                        return fold(Steps<6U>(), before, [&](const uint visit, const Laid_units& last) __attribute__((always_inline)) {
                            const int next = nearest + int(visit / 2U) - 1;
                            const uint voussoir = uint(zone.closed != 0U ? wrapped_index(next, int(count)) : metal::clamp(next, 0, int(count) - 1));
                            const uint2 bricks = cut.rings.nearest(ring, voussoir, share);
                            const uint brick = bricks[visit % 2U];
                            const bool once = (zone.closed != 0U ? visit / 2U < count : next == int(voussoir)) && (visit % 2U == 0U || bricks.y != bricks.x);
                            const Unit_wedge wedge = cut.rings.brick(ring, voussoir, count, brick, heights, grid.tile.stated);
                            const Unit_place unit = units.voussoir(own, index, cut.rings, ring, voussoir, count, brick);
                            const auto laid = [&]() __attribute__((always_inline)) {
                                return with<&Unit_contact::thickness, &Unit_contact::outward>(contact(unit, cut.rings.kind(ring, voussoir, count), wedge, joint, stop, zone.rings.first[ring].joint),
                                    back.value - soffit.value,
                                    found.outward - 0.5F * (soffit + back));
                            };
                            return zone.rings.first[ring].mortar == 0U && once && near(wedge.middle, wedge.half_box)
                                       ? last.met(row_at(units.bond.kinds, unit.kind).vacancy, laid, [&] { return aperture(wedge, joint, stop); })
                                       : last;
                        });
                    };
                    const Laid_units built = found.length > 0.0F && cut.band.value < margin ? fold(Steps<field_rows_limit>(zone.rings.count), held, ringed) : held;
                    return {built.pair, min(built.opening, cut.aperture), max(held.trim, trim)};
                };
                return area.lots.count == 0U && material_zone::sides_of(area) > 0U ? laid_zone() : held;
            };
            return fold(Steps<material_zone_stride>(zones), Laid_units{}, met);
        });
    }
};

// --- [SURFACE_SAMPLING]

inline auto material_units::steps() const -> shading_pattern_steps {
    const auto lifted = [&]() -> shading_pattern_steps {
        const float2 repeats = fit.pitch.x > 0.0F ? float2(fit.repeat) : bond.module(sides(), joint, {}).repeats(FLT_MAX);
        return grid_steps(repeats, angle);
    };
    const Tile_outline scale{{}, pitch()};
    return coursed()                            ? lifted()
           : material_interlocking(bond.tiling) ? grid_steps(pitch(), angle)
                                                : shading_pattern_steps{scale.place(float4(bond.tiling.along)), scale.place(float4(bond.tiling.up)), angle};
}

inline auto material_units::fitted(const Pattern_period period) const -> material_bond_fit {
    const auto laid = [&]() -> material_bond_fit {
        const Bond_module set = bond.module(sides(), joint, metal::abs(angle) > 0.0F ? Pattern_period() : period);
        return {set.pitch, set.joint, period.length, set.closed, set.repeats(FLT_MAX), course(), period.stretch};
    };
    return coursed() && divided() ? laid() : material_bond_fit{};
}

[[gnu::always_inline]] inline auto material_units::module(const Pattern_period period) const -> Unit_module {
    return by_reference([&]() __attribute__((always_inline)) -> Unit_module {
        const metal::float2x2 still(1.0F);
        const bool upright = coursed() && angle == 0.0F;
        const bool ready = fit.pitch.x > 0.0F && metal::all(as_type<uint2>(float2(fit.period)) == as_type<uint2>(period.length)) && as_type<uint>(fit.stretch) == as_type<uint>(period.stretch);
        const Bond_module set = ready       ? Bond_module{bond, joint, float3(fit.pitch), fit.joint, upright ? period.length : float2(0.0F), float2(fit.closed)}
                                : coursed() ? bond.module(sides(), joint, upright ? period : Pattern_period())
                                            : Bond_module{};
        const auto patterned = [&]() __attribute__((always_inline)) {
            const shading_pattern_steps repeat = steps();
            return repeating(bond.tiling.symmetry, metal::float2x2(float2(repeat.along), float2(repeat.up)), period, angle);
        };
        const Repeating_pattern pattern = coursed() ? Repeating_pattern{} : by_reference(patterned);
        const auto closed = [&]() -> Repeating_lattice { return {.stated = still, .laid = still, .period = metal::select(float2(0.0F), period.length, set.closed > 0.0F)}; };
        const float2 span = ready ? metal::max(set.pitch.xy, finest_relief) : pitch();
        return {span, float2(span.x, ready ? fit.course : course()), period.length, set, pattern, upright ? closed() : coursed() ? repeating(steps(), period) : pattern.lattice};
    });
}

// --- [WALLS]

[[gnu::always_inline]] inline auto material_units::owner(const uint object) const -> material_unit_object {
    const uint row = objects.count > 1U ? row_named<&material_unit_object::object>(objects, object) : 0U;
    return row < objects.count ? objects.first[row] : material_unit_object{};
}

inline auto material_units::start(const material_unit_object& wall) const -> float2 {
    const material_wall_line along = wall.datum(material_axis_along);
    const material_wall_line up = wall.datum(material_axis_up);
    const bool2 centered(along.landing == material_landing_middle, up.landing == material_landing_middle);
    return origin + float2(along.place, up.place) - 0.5F * pitch() * float2(centered && !coursed());
}

MEANING("Zone of the pattern, or of the wall past those, counted from a place on the wall") [[gnu::always_inline]] inline auto material_units::zone(
    const uint index, const material_unit_object& wall, const float2 from, const float2 near, const Unit_module& grid) const -> Placed_zone {
    const bool shared = index < zones.count;
    const float2 shift = shared ? start(wall) - from : -from;
    const material_zone stated = zone_at(index, wall);
    const Placed_zone found = stated.homed(near - shift, !shared ? float2(0.0F) : stated.lots.count > 0U ? grid.period : grid.tile.period, grid.course);
    return {with<&material_zone::place>(found.first, metal::packed_float2(float2(found.first.place) + shift)), found.number};
}

MEANING("The wall itself under 0, or the zone counted from 1 whose courses are laid afresh in a frame of its own") [[gnu::always_inline]] inline auto material_units::panel(
    const uint number, const material_unit_object& wall, const float2 near, const Unit_module& whole) const -> Laid_panel {
    return by_reference([&]() __attribute__((always_inline)) -> Laid_panel {
        const auto afresh = [&]() __attribute__((always_inline)) -> Laid_panel {
            const Placed_zone own = zone(number - 1U, wall, start(wall), near, whole);
            const material_zone found = own.zone();
            const metal::float2x2 turned = rotation(found.turn);
            const Repeating_lattice frame{.stated = metal::transpose(turned), .laid = turned, .period = 0.0F};
            const auto endless = with<&material_unit_object::low, &material_unit_object::high, &material_unit_object::left, &material_unit_object::right, &material_unit_object::lines>(
                wall, packed_float3(0.0F), packed_float3(0.0F), material_wall_end{}, material_wall_end{}, material_wall_line_rows{});
            return {
                with<&Unit_module::tile, &Unit_module::bond>(whole, frame, with<&Bond_module::period, &Bond_module::closed>(whole.bond, float2(0.0F), float2(0.0F))),
                endless,
                found.station(0.0F).place,
                own.numbered(number - 1U),
                {},
                found.vault
            };
        };
        return number != 0U ? afresh() : Laid_panel{whole, wall, float2(0.0F)};
    });
}

[[gnu::always_inline]] inline auto material_units::set_out(const Laid_panel& part) const -> Set_out_wall {
    return by_reference([&]() __attribute__((always_inline)) -> Set_out_wall {
        const material_unit_object wall = part.wall;
        const Bond_module module = part.grid.bond;
        const bool upright = angle == 0.0F;
        const material_landing along = wall.datum(material_axis_along).landing;
        const material_landing up = wall.datum(material_axis_up).landing;
        const bool3 sawn(along != material_landing_ends, up != material_landing_ends, false);
        const bool3 ended = float3(wall.high) > float3(wall.low) && bool3(upright, upright, true);
        const float3 first(start(wall), wall.face);
        const float3 room(margin, margin, 0.0F);
        const float3 low = metal::select(float3(-INFINITY, -INFINITY, 0.0F), float3(wall.low) - first + room, ended);
        const float3 high = metal::select(float3(INFINITY), float3(wall.high) - first - room, ended);
        const Unit_box rows{metal::select(low, float3(-INFINITY), sawn), metal::select(high, float3(INFINITY), sawn)};
        const auto cornered = [](const material_wall_end end) {
            return Bond_corner{end.ending, uint(end.corner != 0U), end.angle > 0.0F ? 1.0F / metal::sin(end.angle) - 1.0F : 0.0F, end.returns != 0U};
        };
        const Bond_corners corners{cornered(wall.left), cornered(wall.right), wall.shared};
        const auto landed = [&]() __attribute__((always_inline)) {
            const Unit_place unit = module.at(float3(0.0F, 0.0F, low.z), rows, corners, part.first, {});
            const float3 middle = 0.5F * (float3(unit.whole.low) + float3(unit.whole.high));
            const bool3 centered(along == material_landing_middle, up == material_landing_middle, false);
            const float3 anchor = metal::select(float3(unit.nominal.low), middle, centered);
            return metal::select(float3(0.0F), anchor, sawn && metal::isfinite(anchor));
        };
        const float3 shift = metal::any(sawn) ? landed() : float3(0.0F);
        const Bond_lines lines{wall.lines, wall.edges, first.xy - shift.xy, origin};
        return {module, {low + shift, high + shift}, rows, corners, lines, float3(0.0F, 0.0F, wall.face) - shift, part.zone, part.first};
    });
}

inline auto material_units::batch(const material_lot_rows from, const uint kind, const uint element, const uint object, const float2 place, const float2 period) const -> Unit_draw {
    constexpr uint choosing = 7U;
    constexpr float fewest = 3.0F;
    const float2 middle = (place + 0.5F) * pitch() + 0.5F * float2(gathering.pack);
    const uint taken = metal::min(uint(unit_draws(element, choosing).x * float(gathering.open)), metal::max(gathering.open, 1U) - 1U);
    const bool gathered = metal::all(period == 0.0F || period >= fewest * float2(gathering.pack));
    const auto packed = [&](const uint stream, const float alike) {
        return correlated_draw(unit_draws(element, stream).x, middle, float2(gathering.pack), gathered ? metal::sqrt(alike) : 0.0F, period, branch(branch(seed ^ object, stream), taken), 1.0F);
    };
    const uint served = kind != 0U && row_named<&material_lot::kind>(from, kind) < from.count ? kind : 0U;
    const auto weight = [&](const uint index) { return from.first[index].kind == served ? from.first[index].share : 0.0F; };
    const auto ranked = [&](const uint name) {
        const uint row = row_where(from, [&](const uint index) { return from.first[index].name == name && weight(index) > 0.0F; });
        const auto alike = [&] { return from.first[row].gathered; };
        return packed(name, row < from.count ? alike() : 0.0F);
    };
    const uint found = row_drawn<&material_lot::name>(from, weight, ranked);
    return {element, found < from.count && weight(found) > 0.0F ? from.first[found].name : 0U, packed(0U, gathering.likeness)};
}

inline auto material_units::batched(const Surface_state& held) const -> Unit_identity {
    const Unit_draw drawn = batch(lots, held.unit.own.kind, held.unit.own.element, named(held.object.object, held.object.instance), float3(held.unit.center).xy / pitch() - 0.5F, held.period.length);
    return with<&Unit_identity::lot, &Unit_identity::standing>(held.unit.own, drawn.lot, drawn.standing);
}

[[gnu::always_inline]] inline auto material_units::voussoir(
    const Placed_zone& zone, const uint index, const Zone_rings& rings, const uint ring, const uint number, const uint count, const uint brick) const -> Unit_place {
    const uint kind = row_named<&material_unit_kind::name>(bond.kinds, rings.kind(ring, number, count)) + 1U;
    return {
        .address = rings.address(ring, number, count, brick),
        .kind = kind,
        .zone = zone.numbered(index),
        .projection = row_at(bond.kinds, kind).projection + rings.zone.rings.first[ring].corbel * float(number)
    };
}

MEANING("Corner a unit stands at, 0 for none") inline auto material_units::quoin(const int4 place, const material_unit_object& wall) const -> uint {
    const bool courses = coursed() && place.w == 0 && place.z >= 0;
    return courses && place.x == 0 ? wall.left.corner : courses && place.x == -1 ? wall.right.corner : 0U;
}

inline auto material_units::drawn(const Unit_place& unit, const material_unit_object& wall, const uint object, const uint instance, const Unit_module& grid, const float2 middle) const -> Unit_draw {
    const material_unit_choice_rows choices = wall.choices;
    const auto stated = [](const device int32_t* const at) { return int4(at[0], at[1], at[2], at[3]); };
    const uint row = row_where(choices, [&](const uint index) { return metal::all(stated(choices.first[index].address) == unit.name()); });
    const bool chosen = row < choices.count;
    const material_unit_choice choice = chosen ? choices.first[row] : material_unit_choice{};
    const int4 from = chosen ? stated(choices.first[row].drawn) : unit.name();
    const bool elsewhere = chosen && choice.object != wall.object;
    const uint corner = elsewhere ? 0U : quoin(from, wall);
    const int3 place = corner != 0U ? int3(-1 - int(corner), from.y, from.z) : int3(from.xyz);
    const uint whose = elsewhere ? named(choice.object, instance) : corner != 0U ? 0U : object;
    const uint drawer = from.w != 0 ? branch(whose, uint(from.w)) : whose;
    const material_unit_kind kind = row_at(bond.kinds, unit.kind);
    const auto at_middle = [&](const uint index, const material_lot_rows before) {
        const device material_zone& area = zone_at(index, wall);
        const auto picked = [&] {
            const material_zone copy = zone(index, wall, 0.0F, middle, grid).zone();
            const Surface_location site{float3(middle, 0.0F), float3(1.0F, 0.0F, 0.0F), float3(0.0F, 1.0F, 0.0F)};
            return copy.limit(site).value <= 0.0F && copy.placed(site).outward.value <= 0.0F ? copy.lots : before;
        };
        return area.lots.count > 0U && material_zone::sides_of(area) > 0U ? picked() : before;
    };
    const auto supplied = fold(Steps<material_zone_stride>(zones.count + wall.zones.count), kind.lots.count > 0U ? kind.lots : lots, at_middle);
    const Unit_draw found = batch(supplied, kind.name, metal::max(hashed(int4(place, as_type<int>(drawer)), seed).x, 1U), drawer, float2(place.xy), grid.period);
    return choice.lot != 0U ? with<&Unit_draw::lot>(found, choice.lot) : found;
}

// --- [STAGES]

MEANING("Cuts a gap that waits for it, or takes the cut back") [[gnu::always_inline]] static inline auto gapped(const Surface_state& unit, const float cut) -> Surface_state {
    const float depth = metal::max(cut * unit.gap_depth, 0.0F);
    return unit.raised(unit_coverage(-unit.edge).without_unresolved_variance() * (-cut * depth)).with<&Surface_state::gap_depth>(-cut * metal::abs(unit.gap_depth));
}

[[gnu::always_inline]] static inline auto recessed(const Surface_state& unit) -> Surface_state { return gapped(unit, 1.0F); }

[[gnu::always_inline]] static inline auto faced(const Surface_state& unit) -> Surface_state { return gapped(unit, -1.0F); }

[[gnu::always_inline]] static inline auto pierced(const Surface_state& unit, const float solid = 1.0F) -> Surface_state {
    return unit.with<&Surface_state::surface>(with<&shading_surface_properties::opacity>(unit.surface, unit.surface.opacity * shape_coverage(-unit.unit.opening).value * solid));
}

MEANING("Whether the gap beside a unit runs through the wall, so that no mortar holds in it") static inline auto runs_through(const Surface_state& held) -> bool {
    return held.unit.opening.value + held.edge.value <= 0.0F;
}

static inline auto site_in_view(const Surface_state& held) -> Surface_location {
    const Dual<2> worn = held.surroundings.worn;
    return worn.value > 0.0F ? sunk(held.site, worn) : held.site;
}

MEANING("Mean of what a guide answers over a whole unit on its wall") static inline auto over_unit(const material_guide& guide, const float3 middle, const float3 half_extent, const float3 along)
    -> float {
    const float3 lengthwise = 2.0F * half_extent.x * raster_up(along);
    const float3 upright = 2.0F * half_extent.y * float3(along.yx, 0.0F);
    return guide.mean(raster_up(middle), metal::float2x3(lengthwise, upright));
}

static inline auto from_corner(const Surface_state& held) -> Surface_location {
    const float2 half_extent = float3(held.unit.half_extent).xy;
    const Surface_location at = held.unit.within * wall_axes;
    return present(half_extent) ? at.shifted(float3(half_extent, 0.0F)) : held.site;
}

template <typename Distort>
[[gnu::always_inline]] inline auto material_units::laid(const Surface_state& held, const Distort distorted) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const auto finished =
            [&](const Unit unit, const Unit neighbor, const bool joined, const Dual<2> outline, const Dual<2> opening, const Surface_corner corner, const uint side, const float soundness)
                __attribute__((always_inline)) {
                    const Dual<2> beside = max(unit.edge, 0.0F);
                    const Dual<2> gap = joined ? beside + max(neighbor.edge, 0.0F) : Dual<2>();
                    const Dual<2> toward = gap.value > 0.0F ? min(beside / gap, 0.5F) : Dual<2>();
                    const Dual<2> rise = joined ? mix(unit.face, neighbor.face, toward) : unit.face;
                    const float stated = row_at(bond.joints, side).depth;
                    const float gap_depth = stated > 0.0F ? stated : depth;
                    const float thickness = breadth > 0.0F && gap_depth >= breadth ? breadth : held.surface.thickness;
                    const Surface_unit own = with<&Surface_unit::opening>(unit.laid, breadth > 0.0F && gap_depth > breadth ? min(opening, -outline) : opening);
                    const metal::packed_uint4 joints(uint4(uint4(own.joints).xy, uint4(neighbor.laid.joints).xy));
                    const Surface_unit beside_own =
                        with<&Surface_unit::neighbor, &Surface_unit::neighbor_center, &Surface_unit::neighbor_half_extent, &Surface_unit::neighbor_along, &Surface_unit::joints>(
                            own, neighbor.laid.own, neighbor.laid.center, neighbor.laid.half_extent, neighbor.laid.along, joints);
                    const material_edge_section arris = worked<&material_unit_work::edge, &material_units::edge>(own.own.kind);
                    const auto worn = [&] {
                        const float2 place = metal::saturate(0.5F + 0.5F * safe_div(own.within.point.xy, float3(own.half_extent).xy));
                        const float4 draws = unit_draws(own.own.element, own.face);
                        const float2 ends = metal::mix(draws.xy, draws.zw, place.y);
                        const float side_wear = 2.0F * metal::mix(ends.x, ends.y, place.x);
                        const float damage = 2.0F * unit_draws(own.own.element, own.own.place, own.own.kind, own.own.lot).w / metal::max(soundness, FLT_MIN);
                        const float wear = damage * side_wear;
                        const float scale = metal::mix(1.0F, wear, arris.chips.share);
                        return with<&material_edge_section::width, &material_edge_section::depth, &material_edge_section::chips>(arris,
                            arris.width * scale,
                            arris.depth * scale,
                            with<&material_chipping::share, &material_chipping::slope>(arris.chips, metal::min(arris.chips.share * damage, 0.9F), arris.chips.slope * side_wear));
                    };
                    const material_edge_section profile = arris.chips.active() ? worn() : arris;
                    const Chipped chip = profile.chips.lost(corner.distance(), unit_coverage(outline), unit.stock, own.own.element);
                    return broken_off(held.with<&Surface_state::surface,
                                              &Surface_state::stock,
                                              &Surface_state::edge,
                                              &Surface_state::bed,
                                              &Surface_state::gap,
                                              &Surface_state::gap_depth,
                                              &Surface_state::element,
                                              &Surface_state::part,
                                              &Surface_state::lot,
                                              &Surface_state::wear,
                                              &Surface_state::corner,
                                              &Surface_state::unit>(with<&shading_surface_properties::thickness>(held.surface, thickness),
                                              unit.stock,
                                              outline,
                                              held.height + rise,
                                              gap,
                                              gap_depth,
                                              own.own.element,
                                              row_named<&material_unit_kind::name>(bond.kinds, own.own.kind),
                                              own.own.lot,
                                              0.0F,
                                              corner,
                                              joined ? beside_own : own)
                                          .raised(rise + profile.fall(outline)),
                        chip);
                };
        const float2 drawn_extent = float3(held.unit.half_extent).xy;
        const auto supplied = [&]() __attribute__((always_inline)) {
            const Unit_identity own = held.unit.own;
            const Unit_identity taken = own.lot != 0U || own.standing != 0.5F || own.element == 0U ? own : batched(held);
            const Unit_distortion distortion = distorted(taken, float3(held.unit.center), held.period.length);
            const field_section molded = molding(taken.kind);
            const float2 up = held.unit.address[2] == material_leaf_voussoir ? float2(1.0F, 0.0F) : float3(held.unit.along).yx;
            const Dual<2> fallen = molded.stated() ? molded(plane_axis(held.unit.within, up), 2.0F * metal::dot(metal::abs(up), drawn_extent)) : Dual<2>();
            const auto fired = [&](const Surface_unit& raw, const Dual<2> distance, const Unit_distortion change) __attribute__((always_inline)) -> Unit {
                const float2 extent = float3(raw.half_extent).xy;
                const Unit_frame frame{0.0F, extent, float2(1.0F, 0.0F), joint, raw.own.kind};
                const material_tolerance by = worked<&material_unit_work::tolerance, &material_units::tolerance>(frame.kind);
                const auto pose = Unit_layout<Distort>::Unit_pose::of(by, cell_words(raw.own.element), frame);
                const Surface_location local = turned_by(metal::transpose(pose.turned), raw.within.shifted(float3(-pose.shift, 0.0F)));
                const auto normal = border_normal(raw.within, distance);
                const Dual<2> setback = distance + plane_axis(local, normal.value()) - plane_axis(raw.within, normal.value()) + pose.setback(frame, change, normal, plane_axis(local, frame.axis));
                const metal::float2x2 axes = rotation(float3(raw.along).xy);
                const float2 center = float3(raw.center).xy + axes * pose.shift;
                const auto shifted = with<&Surface_unit::within, &Surface_unit::half_extent, &Surface_unit::center, &Surface_unit::along>(raw,
                    local,
                    metal::packed_float3(float3(pose.extent(frame, change), raw.half_extent.z)),
                    metal::packed_float3(float3(center, raw.center.z)),
                    metal::packed_float3(float3(axes * pose.turned[0], 0.0F)));
                return {shifted, setback, plane_axis(local, pose.lean) + pose.proud, held.stock, 1.0F};
            };
            const bool unfired = metal::isfinite(held.unit.set_out.value);
            const bool joined = unfired && held.unit.neighbor.element != 0U;
            const auto beside = [&]() __attribute__((always_inline)) {
                const float2 center = float3(held.unit.neighbor_center).xy;
                const auto axes = rotation(float3(held.unit.neighbor_along).xy);
                const Surface_location there = turned_by(rotation(float3(held.unit.along).xy), held.unit.within).shifted(float3(float3(held.unit.center).xy - center, 0.0F));
                const Surface_unit raw{
                    .own = held.unit.neighbor,
                    .within = turned_by(metal::transpose(axes), there),
                    .half_extent = held.unit.neighbor_half_extent,
                    .center = held.unit.neighbor_center,
                    .along = held.unit.neighbor_along
                };
                return fired(raw, held.edge - 2.0F * held.unit.set_out.field(), distorted(raw.own, float3(raw.center), held.period.length));
            };
            const Surface_unit raw = with<&Surface_unit::own>(held.unit, taken);
            const Unit placed = unfired ? fired(raw, held.edge, distortion) : Unit{raw, held.edge, Dual<2>(), held.stock, 1.0F};
            const material_crown risen = worked<&material_unit_work::crown, &material_units::crown>(taken.kind);
            const float2 extent = float3(placed.laid.half_extent).xy;
            const Dual<2> face = present(extent) ? risen.raised(placed.laid.within, extent, placed.edge, 0.5F * distortion.curvature * extent * extent) + fallen : Dual<2>();
            const Unit unit = with<&Unit::face>(placed, placed.face + face);
            return finished(unit, joined ? beside() : unit, joined, unit.edge, held.unit.opening, {.across = unit.edge, .visibility = 1.0F}, 0U, distortion.soundness);
        };
        const auto undivided = [&]() __attribute__((always_inline)) {
            const Surface_unit whole{.own = {held.element, held.element, held.part, 0U}, .within = held.stock * wall_axes};
            return !present(drawn_extent) && held.edge.value <= -FLT_MAX ? held.with<&Surface_state::unit>(whole) : metal::isfinite(held.bed.value) ? held : supplied();
        };
        const auto pieced = [&]() __attribute__((always_inline)) {
            const material_unit_object belongings = owner(held.object.object);
            const Unit_module whole = module(held.period);
            const Surface_location face = site_in_view(held) * wall_axes;
            const float2 first = start(belongings);
            const Surface_location still = face.shifted(float3(-first, 0.0F));
            const auto panelled = [&](const uint index, const uint before) {
                const device material_zone& area = zone_at(index, belongings);
                const auto enters = [&] {
                    const material_zone found = zone(index, belongings, first, still.point.xy, whole).zone();
                    return found.limit(still).value <= 0.0F && found.placed(still).outward.value < 0.0F;
                };
                return area.lots.count == 0U && area.panel != 0U && material_zone::sides_of(area) > 0U && enters() ? index + 1U : before;
            };
            const uint number = fold(Steps<material_zone_stride>(coursed() ? zones.count + belongings.zones.count : 0U), 0U, panelled);
            const Laid_panel part = panel(number, belongings, still.point.xy, whole);
            const Unit_module grid = part.grid;
            const Surface_location wall = still.shifted(float3(-part.place, 0.0F));
            const Surface_location solid = part.unrolled(turned_by(grid.tile.stated, wall));
            const bool deep = coursed() && angle == 0.0F && number == 0U && belongings.high.z > belongings.low.z;
            const uint facing = deep ? side_in_view(metal::abs(solid.normal())) : 0U;
            const int2 lanes = facing == 0U ? int2(0, 1) : facing == 1U ? int2(2, 1) : int2(0, 2);
            const auto seen_on = [&](const float3 point) { return float3(point[lanes.x], point[lanes.y], 0.0F); };
            const Surface_location at = facing == 0U ? solid : solid.mapped(seen_on, 1.0F);
            const float reach = widest() + straying() + metal::min(metal::max(at.span().x, at.span().y), coursed() ? metal::min(grid.pitch.x, grid.pitch.y) : metal::max(grid.pitch.x, grid.pitch.y));
            const Unit_layout<Distort> base{
                solid, at, grid, *this, lanes, first + part.place, distorted, belongings, reach, named(held.object.object, held.object.instance), held.object.instance, part.vault
            };

            const auto arches = facing == 0U ? base.zoned(wall) : typename Unit_layout<Distort>::Laid_units{};
            const auto fenced = [&] {
                const auto beyond = [&](const float2 axis, const float2 limits) {
                    const Dual<2> along = plane_axis(still, axis) + metal::dot(first, axis);
                    return limits.y > limits.x ? max(along - limits.y, limits.x - along) : Dual<2>(-INFINITY);
                };
                return max(beyond(float2(1.0F, 0.0F), float2(belongings.low.x, belongings.high.x)), beyond(float2(0.0F, 1.0F), float2(belongings.low.y, belongings.high.y)));
            };
            const material_set_corner_rows edges = belongings.edges;
            const auto outlined = [&]() __attribute__((always_inline)) {
                struct Faces {
                    Closed_outline loop = {};
                    Dual<2> walls = INFINITY;
                    Dual<2> openings = INFINITY;
                    float area = 0.0F;
                };

                const auto visited = [&](const Faces& before, const float3 from, const float2 to, const float2 anchor, const bool closes) __attribute__((always_inline)) -> Faces {
                    const Closed_outline loop = with<&Closed_outline::last>(before.loop, float3(from.xy - first, from.z)).extended(float3(to - first, 0.0F), still.point.xy, 0U);
                    const float2 chord = to - from.xy;
                    const float area = before.area + 0.5F * wedge(from.xy - anchor, chord) + material_segment_area(metal::length_squared(chord), from.z);
                    const auto closed_ring = [&]() __attribute__((always_inline)) -> Faces {
                        const Dual<2> line = loop.distance(still);
                        return area > 0.0F ? Faces{{}, min(before.walls, line), before.openings} : Faces{{}, before.walls, min(before.openings, line)};
                    };
                    return closes ? closed_ring() : Faces{loop, before.walls, before.openings, area};
                };
                const Faces found = Bond_lines::traced(edges, Faces{}, visited);
                return max(found.walls.value < INFINITY ? found.walls : Dual<2>(-INFINITY), -found.openings);
            };
            const Dual<2> outside = facing == 0U && edges.count > 0U ? outlined() : Dual<2>(-INFINITY);
            const Dual<2> trim = max(max(arches.trim, outside), coursed() && angle == 0.0F ? Dual<2>(-INFINITY) : fenced());
            const auto tiles = !coursed() && trim.value < reach ? base.tiled(trim) : typename Unit_layout<Distort>::Tiling{};
            const bool filled = tiles.inside.outline.row.inside != 0U;
            const Laid_panel laid_in = filled ? base.panel(tiles.inside) : part;
            const auto inside = [&]() __attribute__((always_inline)) -> Unit_layout<Distort> {
                const auto local = [&](const Surface_location& place) { return turned_by(laid_in.grid.tile.stated, place.shifted(float3(-laid_in.place, 0.0F))); };
                const Surface_location site = local(still);
                return {site, site, laid_in.grid, *this, lanes, first + laid_in.place, distorted, belongings, reach, base.object, base.instance};
            };
            const Unit_layout<Distort> layout = filled ? inside() : base;
            const auto searched = [&]() __attribute__((always_inline)) { return coursed() || filled ? layout.courses(set_out(laid_in), max(trim, tiles.rim)) : tiles.tiles; };
            const auto found = trim.value < reach ? searched() : typename Unit_layout<Distort>::Laid_units{};
            const auto pair = found.pair.met(arches.pair.first).met(arches.pair.second);
            const Unit unit = pair.first.distance < FLT_MAX ? layout.finished(pair.first) : Unit{.laid = {.within = at}, .edge = reach, .stock = at * wall_axes, .open = 1.0F};
            const bool joined = pair.second.distance < FLT_MAX;
            const Unit neighbor = joined ? layout.finished(pair.second) : unit;
            const float3 footprints = unit.laid.within.span() * 0.5F / float3(unit.laid.half_extent);
            const float seen = pair.first.distance < FLT_MAX ? frequency_clamp(metal::max3(footprints.x, footprints.y, footprints.z)) : 1.0F;
            const auto merged = [&] {
                const float open =
                    coursed() || material_interlocking(bond.tiling) || arches.pair.first.distance < FLT_MAX ? unit.open : 1.0F - (1.0F - base.openness()) * (filled ? 1.0F - unit.open : 1.0F);
                const Dual<2> mean = -sqrt(unit.edge.slope_energy().without_unresolved_variance()) * metal::sin(metal::asin(1.0F - 2.0F * open) / 3.0F);
                return mix(mean, unit.edge, seen) + unresolved_slopes(unit.edge, 1.0F, seen);
            };
            const Dual<2> outline = seen < 1.0F ? merged() : unit.edge;
            const Dual<2> opening = min(min(min(arches.opening, -outside), found.opening), unit.laid.opening);
            return finished(unit, neighbor, joined, outline, opening, with<&Surface_corner::visibility>(pair.first.corner, seen), pair.first.side, pair.first.distortion.soundness);
        };
        return divided() ? pieced() : undivided();
    });
}

[[gnu::always_inline]] inline auto material_units::operator()(const Surface_state held) const -> Surface_state {
    const auto lotted = [&]() __attribute__((always_inline)) {
        const Unit_identity taken = batched(held);
        return held.with<&Surface_state::unit, &Surface_state::lot>(with<&Surface_unit::own>(held.unit, taken), taken.lot);
    };
    const bool found = !divided() && metal::isfinite(held.bed.value) && held.unit.own.element != 0U;
    return !found ? pierced(recessed(laid(held))) : lots.count > 0U ? lotted() : held;
}

#endif
