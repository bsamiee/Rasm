#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/fields/field.h" // IWYU pragma: export
#include "graphics/shading/fields/section.h"
#include "graphics/shading/fields/symmetry.h"
#include "graphics/shading/primitives.h"

#include "unit_list.h"
#include "zones.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_bond_depth = 6, material_bond_count = 4096, material_bond_halvings = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) material_joining : uint32_t {
    material_joining_none MEANING("Each place is a piece of its own"),
    material_joining_along MEANING("Places beside each other are one piece"),
    material_joining_up MEANING("Places above each other are one piece"),
    material_joining_both MEANING("Places touching each other are one piece")
} material_joining;

typedef enum __attribute__((enum_extensibility(closed))) material_vacancy : uint32_t {
    material_vacancy_none MEANING("A unit is laid"),
    material_vacancy_joint MEANING("The joints around it run through as one, as a rising joint drawn wide"),
    material_vacancy_open MEANING("Nothing does, as a cavity or a hole through a pierced wall")
} material_vacancy;

// --- [UNITS]

typedef struct SUBJECT(form) material_unit_kind {
    uint32_t name WORD("Name a glaze, a finish or a kiln finds the kind by");
    float projection PARAMETER(parameter_unit_meter, -0.5F, 0.5F, "Distance its face stands proud of what it stands in, set back below 0. A brick in a course that oversails adds its own")
        USUAL(-0.02F, 0.06F);
    material_vacancy vacancy MEANING("What stands in its place where no unit is laid");
    float turn PARAMETER(parameter_unit_radian, -1.5F, 1.5F, "Turn about its height, right end inward, one arris left in the face, as a brick set cornerwise in a dogtooth course")
        USUAL(0.0F, 0.7854F);
    material_lot_rows lots MEANING("Lots it comes from, those of the layout where none is stated");
    field_section section MEANING("Section up its face from half its height below the middle to half above it, over that height, as a plinth bevel, a bullnose or a cut ogee. In a ring it runs from "
                                  "the soffit to the back. Heights below 0 lie "
                                  "behind the face, and the ends and the top of the wall show them cut away");
} material_unit_kind;

ROWS(material_unit_kind);

typedef struct SUBJECT(form) material_unit_size {
    packed_float3 size PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Finished length, height and depth of a unit laid beside those of the wall");
} material_unit_size;

ROWS(material_unit_size);

typedef struct SUBJECT(joints) material_joint_width {
    uint32_t name WORD("Name a pointing finds the joint by");
    float width PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width of the gap between two units, 0 for that of the wall as far as its range allows, so a range of 0 stays closed") USUAL(0.0F, 0.02F);
    float least PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Narrowest it may become over that width where a row has to end on a line");
    float most PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Widest it may become there, over that width") USUAL(0.0F, 2.0F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth of the gap where nothing fills it, 0 for that of the wall") USUAL(0.002F, 0.05F);
#ifdef __METAL_VERSION__
    auto give() const -> float2 { return width * float2(metal::min(least - 1.0F, 0.0F), metal::max(most - 1.0F, 0.0F)); }
#endif
} material_joint_width;

ROWS(material_joint_width);

// --- [ROWS]

typedef struct SUBJECT(pattern) material_division_unit {
    packed_float3 span PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Lengths, heights and depths of a unit it takes along the axis, each with its joint, 0 for all that is left");
    packed_float3 around PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Lengths, heights and depths it shows on the other wall where it is laid first at a corner, 0 where it ends with its own depth");
    packed_float3 back PARAMETER(parameter_unit_one,
        0.0F,
        64.0F,
        "Lengths, heights and depths it takes at the back of the wall where a side of it is cut on the splay, as on a king closer. Its joint slants from the one to the other. 0 for those at its "
        "face");
    float taper PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Width lost from tail to head on the face, below 0 where the tail narrows");
    float head_lap PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance the head reaches under the second course above, 0 for one exposed face");
    float peg PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from the head to the hanging hole, beyond the head lap");
    uint32_t count PARAMETER(parameter_unit_one, 0, material_bond_count, "Times it is laid in a row, 0 for once");
    uint32_t kind ENTRY("kinds", "Kind of unit it is, as stretcher, header or closer, that of the unit it stands in where none is stated");
    uint32_t inside ENTRY("divisions", "Division its inside follows, none for one whole unit");
    uint32_t size ENTRY("sizes", "Size its lengths, heights and depths count, that of the wall where none is stated");
    uint32_t quarters PARAMETER(parameter_unit_one, 0, 3, "Quarter turns of the piece in its place");
} material_division_unit;

ROWS(material_division_unit);

typedef struct material_row_ending {
    uint32_t name WORD("Name an end of the wall asks for it by, as squint");
    uint32_t reserved;
    material_division_unit_rows units MEANING("Units laid once at that end, from the end inward");
} material_row_ending;

ROWS(material_row_ending);

typedef struct SUBJECT(pattern) material_division {
    material_division_unit_rows first MEANING("Units laid once where the row begins, as a quoin header and its closer. Without a first end they drop out");
    material_division_unit_rows units MEANING("Units laid again and again, in order");
    material_division_unit_rows last MEANING("Units laid once where the row ends, from the end inward");
    material_row_ending_rows endings MEANING("Units laid in place of those where the end of a wall names them");
    material_axis axis;
    material_row_cut cut MEANING("Where a row is cut that its joints cannot bring out whole");
    uint32_t joint ENTRY("joints", "Joint between its units, as bed or perpend");
    uint32_t drawing ENTRY("drawings", "Drawing that divides the face in place of a row");
    packed_float3 shift PARAMETER(parameter_unit_one, -64.0F, 64.0F, "Lengths, heights and depths the row starts at, where no unit is laid first");
    packed_float3 advance PARAMETER(parameter_unit_one, -64.0F, 64.0F, "Further shift with each course or place of the division around it");
    packed_float3 stray PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Largest further shift drawn for each course, either way") USUAL(0.0F, 0.5F);
    packed_float3 least PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Narrowest piece a cut may leave, a narrower one sharing with the unit beside it, 0 for a quarter of a unit") USUAL(0.0F, 0.5F);
    packed_float3 scatter PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Largest departure of each joint of the row from its place, in lengths, heights and depths, as between boards of uneven length");
    uint32_t halvings PARAMETER(parameter_unit_one,
        0,
        material_bond_halvings,
        "Times a block of one length and one height is halved at random across its longer side, as random ashlar, the lines between blocks and halves astray by the scatter. 0 for a row");
    uint32_t shuffled PARAMETER(parameter_unit_one, 0, 1, "1 to lay the units of each repeat in an order of its own, as in wild bond or boards of mixed length");
    float side_lap PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Least stagger of the joints of adjacent courses, on half steps of this length");
    float corbel PARAMETER(parameter_unit_meter, -0.5F, 0.5F, "Distance each unit stands out past the one before it, as courses that oversail, or back below 0 as a batter") USUAL(-0.03F, 0.06F);
} material_division;

ROWS(material_division);

// --- [DRAWINGS]

typedef struct SUBJECT(pattern) material_bond_letter {
    uint32_t kind ENTRY("kinds", "Kind of unit the letter stands for");
    uint32_t inside ENTRY("divisions", "Division its inside follows, as the ground between glazed bricks, none for one whole unit");
    uint32_t quarters PARAMETER(parameter_unit_one, 0, 3, "Quarter turns of the piece in its place");
    material_joining joined;
    uint32_t instead ENTRY("kinds", "Kind the letter takes the place of in a diaper, any where none is stated");
    uint32_t longest PARAMETER(parameter_unit_one, 0, material_bond_count, "Places one piece joins at most, as a tile no longer than four squares, 0 for any number");
} material_bond_letter;

ROWS(material_bond_letter);

typedef struct material_bond_mark {
    uint32_t letter ENTRY("letters", "Letter in this place");
} material_bond_mark;

ROWS(material_bond_mark);

typedef struct SUBJECT(pattern) material_bond_drawing {
    material_bond_letter_rows letters MEANING("Pieces the letters of the drawing stand for");
    material_bond_mark_rows marks MEANING("Places as the drawing is seen, from its top course down and each course from left to right");
    uint32_t columns PARAMETER(parameter_unit_one, 1, material_bond_count, "Places in one course of the drawing");
    uint32_t step PARAMETER(parameter_unit_one, 0, material_bond_count, "Places it moves to the right each time it repeats upward, as a diagonal");
    packed_float3 across PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Lengths, heights and depths of a unit one place takes along the wall");
    packed_float3 rise PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Lengths, heights and depths of a unit one place takes up the wall");
    uint32_t perpend ENTRY("joints", "Joint between places beside each other");
    uint32_t bed ENTRY("joints", "Joint between places above each other");
    uint32_t plan PARAMETER(parameter_unit_one, 0, 1, "1 for a course drawn in plan, from the back of the wall down to its face");
    uint32_t reserved;
#ifdef __METAL_VERSION__
    auto extent() const -> int2 { return metal::max(int2(int(columns), int(marks.count / metal::max(columns, 1U))), 1); }

    auto letter(const int2 place) const -> uint;
#endif
} material_bond_drawing;

ROWS(material_bond_drawing);

// --- [TILINGS]

typedef struct SUBJECT(pattern) material_outline_corner {
    packed_float4 place PARAMETER(parameter_unit_one, -64.0F, 64.0F, "Place of the corner: lengths and heights of a unit across, then lengths and heights up, each with its joint");
    float bulge PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Bulge of the side that leaves it: tangent of a quarter of its arc, 0 straight");
} material_outline_corner;

ROWS(material_outline_corner);

typedef struct SUBJECT(pattern) material_sett {
    uint32_t ring PARAMETER(parameter_unit_one, 0, 255, "Ring from the foot, counted from zero");
    uint32_t first PARAMETER(parameter_unit_one, 0, 2047, "First place in the ring from its stated turn, counted from zero");
    uint32_t count PARAMETER(parameter_unit_one, 0, 2048, "Consecutive places to receive this kind, zero for the whole ring");
    uint32_t kind ENTRY("kinds", "Kind laid here");
} material_sett;

ROWS(material_sett);

typedef struct SUBJECT(pattern) material_tile_outline {
    material_outline_corner_rows corners MEANING("Corners of the unit in turn, from x toward y, along the middle of its joints. Two straight ones span a rectangle, two with a bulge of 1 a disc");
    uint32_t kind ENTRY("kinds", "Kind of unit it is, as dot or infill");
    material_sett_rows setts MEANING("Kinds laid by ring and place, a later run taking precedence");
    float turn PARAMETER(parameter_unit_radian, -6.284F, 6.284F, "First joint of the rings when kinds have stated places, otherwise drawn");
    float ring PARAMETER(
        parameter_unit_one, 0.0F, 64.0F, "Width of the rings of setts that divide it around its foot, in lengths of a unit, each sett about as long as its ring is wide. 0 for one whole unit");
    packed_float4 foot PARAMETER(parameter_unit_one, -64.0F, 64.0F, "Origin for courses or rings, in the terms of the corners");
    uint32_t inside ENTRY("divisions", "Division that fills the outline with courses, none for rings or one whole unit");
    uint32_t size ENTRY("sizes", "Size the courses count, that of the layout where none is stated");
    packed_float4 along PARAMETER(parameter_unit_one, -64.0F, 64.0F, "Direction of the courses in the terms of the corners, the first side or longer side of a rectangle where none is stated");
} material_tile_outline;

ROWS(material_tile_outline);

typedef struct SUBJECT(pattern) material_tiling {
    material_tile_outline_rows outlines MEANING("Units of one repeat, those its symmetry gives left out");
    packed_float4 along PARAMETER(parameter_unit_one, -64.0F, 64.0F, "First step after which they repeat, in the terms of the corners");
    packed_float4 up PARAMETER(parameter_unit_one, -64.0F, 64.0F, "Second step after which they repeat");
    packed_float2 scatter PARAMETER(
        parameter_unit_one, 0.0F, 0.5F, "Largest departure of shared corners in lengths and heights. Without outlines the stones are fitted to one another over this range");
    float stray PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Row shift in unit lengths for drawn outlines. In fitted courses the share of the choice to split that runs along a bed");
    float coursing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 fits irregular polygons. Above 0 fit stones between wandering beds, the fraction of their rise suppressed, up to level at 1");
    shading_symmetry symmetry MEANING("Turns and reflections that lay the outlines again within the repeat");
} material_tiling;

// --- [BONDS]

typedef struct material_bond {
    material_unit_kind_rows kinds MEANING("Kinds of unit the bond lays");
    material_unit_size_rows sizes MEANING("Sizes laid beside those of the wall, as Roman brick beside standard");
    material_joint_width_rows joints MEANING("Joints its rows and drawings name, as perpend and bed. Lengths, heights and depths count the first");
    material_bond_drawing_rows drawings MEANING("Drawings on squared paper, as hazarbaf, mu'aqqali or herringbone");
    material_division_rows divisions MEANING("The first divides the whole wall, and units name the ones inside them");
    material_tiling tiling MEANING("Units whose outlines interlock, as hexagons, scales or fitted stones, each whole or divided in its own frame");
    uint32_t diaper ENTRY("drawings", "Drawing laid over the bond, which picks the kind of each unit whose middle it covers, as burnt headers in lozenges");
    float pinnings PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of wide junctions packed with a stone, or of places split into stacks in a course. Small stones take the second kind where given");
#ifdef __METAL_VERSION__
    auto module(const float3 size, const float2 joint, const Pattern_period period) const -> struct Bond_module;

    auto between(const uint entry, const float2 joint, const int lane = 0) const -> material_joint_width {
        const float own = joint[lane & 1];
        const material_joint_width stated = row_at(joints, entry);
        const float width = stated.width > 0.0F ? stated.width : metal::clamp(own, stated.least * own, stated.most * own);
        return entry - 1U < joints.count ? with<&material_joint_width::width>(stated, width) : material_joint_width{.width = own, .least = 1.0F, .most = 1.0F};
    }
#endif
} material_bond;

static_assert(sizeof(material_unit_kind) == 56U && sizeof(material_joint_width) == 20U && sizeof(material_division_unit) == 68U && sizeof(material_row_ending) == 24U);
static_assert(sizeof(material_division) == 160U && sizeof(material_tile_outline) == 88U && sizeof(material_tiling) == 88U && sizeof(material_bond_letter) == 24U && sizeof(material_bond_drawing) == 80U
              && sizeof(material_bond) == 176U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
MEANING("Middle of a drawing cell as a fraction of its span, from the left or from the top. A host reads the picture or stroke here once and gives material_bond_mark rows in reading "
        "order") static inline float material_cell_middle(const uint32_t index, const uint32_t count) {
    return (STATIC_CAST(float, index) + 0.5F) / STATIC_CAST(float, count);
}
#endif

static inline bool material_interlocking(const material_tiling tiling) { return tiling.outlines.count == 0U && (tiling.scatter.x > 0.0F || tiling.scatter.y > 0.0F); }

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Tile_outline {
    material_tile_outline row;
    float2 pitch MEANING("Length and height of a unit, each with its joint");

    auto place(const float4 reach) const -> float2 { return float2(metal::dot(reach.xy, pitch), metal::dot(reach.zw, pitch)); }

    auto squared() const -> bool { return row.corners.count == 2U && row.corners.first[0].bulge == 0.0F; }

    auto count() const -> uint { return squared() ? 4U : row.corners.count; }

    auto corner(const uint next) const -> float3 {
        const uint index = next % count();
        const auto stated = [&](const uint entry) { return float3(place(float4(row.corners.first[entry].place)), row.corners.first[entry].bulge); };
        const auto boxed = [&] { return float3(stated(uint(index == 1U || index == 2U)).x, stated(uint(index > 1U)).y, 0.0F); };
        return squared() ? boxed() : stated(index);
    }

    auto box() const -> float4 {
        const auto wider = [&](const uint index, const float4 held) {
            const float3 from = corner(index);
            const float2 to = corner(index + 1U).xy;
            const float2 sag = 0.5F * from.z * float2(to.y - from.y, from.x - to.x);
            return float4(metal::min(held.xy, metal::min(from.xy, to) + metal::min(sag, 0.0F)), metal::max(held.zw, metal::max(from.xy, to) + metal::max(sag, 0.0F)));
        };
        return fold(Steps<field_rows_limit>(count()), float4(INFINITY, INFINITY, -INFINITY, -INFINITY), wider);
    }

    auto solid(const float2 joint) const -> float {
        const auto sided = [&](const uint index, const float held) {
            const float3 from = corner(index);
            const float2 chord = corner(index + 1U).xy - from.xy;
            const float run = curve_side_length(chord, from.z);
            const float bowed = material_segment_area(metal::length_squared(chord), from.z);
            return held + 0.5F * wedge(from.xy, chord) + bowed - 0.5F * run * metal::length(safe_normalize(float2(chord.y, -chord.x)) * joint);
        };
        const float setts = row.ring > 0.0F ? metal::saturate(1.0F - safe_div(joint.x, row.ring * pitch.x)) : 1.0F;
        return metal::max(fold(Steps<field_rows_limit>(count()), 0.0F, sided), 0.0F) * setts * setts;
    }
};

struct Bond_corner {
    uint ending MEANING("Name of the ending the rows take there, 0 for the units they lay first and last") = 0U;
    uint turns MEANING("1 where another wall meets this one there") = 0U;
    float flare MEANING("Longer a depth shows on a wall that is not square to the other: 1 over the sine of the angle between their faces, less 1") = 0.0F;
    bool returns MEANING("A course begins there as the next one of its height and kind, on the second of two walls that meet. At one end alone it is reversed bond") = false;
};

struct Bond_corners {
    Bond_corner low;
    Bond_corner high;
    uint shared MEANING("Fewest pieces a cut is shared over, as three alike in the middle of a pier, 0 for as few as its narrowest piece allows") = 0U;
};

struct Unit_box {
    metal::packed_float3 low;
    metal::packed_float3 high;

    auto through(const int lane, const float depth) const -> float {
        return lane != 2 && metal::isfinite(low[2]) && metal::isfinite(high[2]) ? metal::saturate(safe_div(depth - low[2], high[2] - low[2])) : 0.0F;
    }
};

struct Unit_place {
    Unit_box whole MEANING("Finished clay of the whole unit, joints taken off");
    Unit_box piece MEANING("What cuts by the wall, a panel or the setting out left of it");
    Unit_box nominal MEANING("That piece with half of each joint as it was laid. Nominal boxes fill the wall");
    metal::packed_int3 address MEANING("Place along its course, course and leaf, which names one unit"){0, 0, 0};
    uint key = cell_root(0U);
    uint kind = 0U;
    uint quarters = 0U;
    uint size MEANING("Entry of the sizes it was laid with, 0 for the unit of the wall") = 0U;
    uint turned MEANING("End of its course where it belongs to the wall that meets this one, 1 the first and 2 the last, 0 where it is its own") = 0U;
    uint zone MEANING("Zone it was laid in and which copy of it, 0 for the wall around") = 0U;
    float projection MEANING("Distance its face stands proud of the wall line, with all it stands in") = 0.0F;
    float taper = 0.0F;
    float covered = 0.0F;
    float4 splay MEANING("Outward shift of left, right, foot and head through the wall, in the axes of the courses") = 0.0F;
    metal::packed_uint3 low_joints MEANING("Joint on each lower side, none where the wall ends"){0U, 0U, 0U};
    metal::packed_uint3 high_joints{0U, 0U, 0U};
    int course MEANING("Place in the row last divided, which rows inside it shift by") = 0;
    uint parted MEANING("Axes divided so far, a bit for each") = 0U;
    uint inside MEANING("Division its inside follows, none once it is whole") = 1U;
    uint opposite MEANING("Division its last end is laid by where that is another, as in reversed bond") = 0U;

    auto corner(const float4 face, const float4 part, const bool2 upper) const -> float2 {
        const float2 point = metal::select(part.xy, part.zw, upper);
        const float height = metal::saturate(safe_div(point.y - face.y, face.w - face.y));
        const float loss = metal::min(metal::abs(taper), face.z - face.x) * (taper > 0.0F ? height : 1.0F - height);
        return float2(metal::clamp(point.x, face.x + 0.5F * loss, face.z - 0.5F * loss), point.y);
    }

    MEANING("Address and zone, which no other unit of its wall has") auto name() const -> int4 { return int4(int3(address), int(zone)); }

    auto divided(const int lane) const -> bool { return ((parted >> uint(lane)) & 1U) != 0U; }

    [[gnu::always_inline]] auto cut(const int lane, const float2 clay, const float2 limits, const float gap, const uint joint, const int place) const -> Unit_place {
        return by_reference([&]() __attribute__((always_inline)) -> Unit_place {
            const float2 left(metal::max(clay.x, limits.x), metal::min(clay.y, limits.y));
            const bool2 inner(left.x - 0.5F * gap > piece.low[lane], left.y + 0.5F * gap < piece.high[lane]);
            const int outer = address[lane];
            Unit_place next = *this;
            next.whole.low[lane] = clay.x;
            next.whole.high[lane] = clay.y;
            next.piece.low[lane] = left.x;
            next.piece.high[lane] = left.y;
            next.nominal.low[lane] = inner.x ? left.x - 0.5F * gap : nominal.low[lane];
            next.nominal.high[lane] = inner.y ? left.y + 0.5F * gap : nominal.high[lane];
            next.low_joints[lane] = inner.x ? joint : low_joints[lane];
            next.high_joints[lane] = inner.y ? joint : high_joints[lane];
            next.address[lane] = divided(lane) ? (outer + int(outer >= 0)) * int(material_bond_count) + place : place;
            next.key = shading_mixed_word(key + as_type<uint>(place));
            next.course = place;
            next.parted = parted | (1U << uint(lane));
            return next;
        });
    }
};

struct Bond_lines {
    material_wall_line_rows lines;
    material_set_corner_rows edges;
    float2 start;
    float2 origin;

    struct Limit {
        float place;
        uint entry = 0U;
        bool crosses = false;
    };

    struct Stretch {
        Limit low;
        Limit high;
        int before = 0;
        int after = 0;
    };

    template <typename State, typename Side, typename... Continue>
    [[gnu::always_inline]] static auto traced(const material_set_corner_rows corners, const State initial, const Side side, const Continue... continuing) -> State {
        struct Ring {
            State result;
            float2 first;
            bool opens;
        };

        const auto visited = [&](const uint index, const Ring& held) __attribute__((always_inline)) {
            const material_set_corner from = corners.first[index];
            const bool closes = index + 1U == corners.count || corners.first[index + 1U].ring != from.ring;
            const float2 first = held.opens ? float2(from.place) : held.first;
            const float2 to = closes ? first : float2(corners.first[index + 1U].place);
            return Ring{side(held.result, float3(float2(from.place), from.bulge), to, first, closes), first, closes};
        };
        return fold(Steps<field_rows_limit>(corners.count), Ring{initial, float2(0.0F), true}, visited, [&](const Ring& held) { return (... && continuing(held.result)); }).result;
    }

    auto meets(const float2 point, const float slack) const -> bool {
        const auto near = [&](const bool, const float3 from, const float2 to, const float2, const bool) { return outline_side(from, to, point, 0U).reach <= slack; };
        return traced(edges, false, near, [](const bool found) { return !found; });
    }

    auto stretch(const int lane, const float3 point, const Unit_place& held, const float gap, const float lead, const float span, const float slack) const -> Stretch {
        const float low = held.piece.low[lane];
        const float high = held.piece.high[lane];
        const Stretch wall{{low}, {high}};
        const auto along = [&](const uint index, const Stretch found) {
            const material_wall_line line = lines.first[index];
            const float at = line.place + origin[lane] - start[lane];
            const bool edge = metal::abs(at - low) <= slack || metal::abs(at - high) <= slack;
            const auto reveal = [&] {
                const int across = 1 - lane;
                const float middle = 0.5F * (held.piece.low[across] + held.piece.high[across]);
                const float other = metal::isfinite(middle) ? middle : point[across];
                return meets(start + (lane == 0 ? float2(at, other) : float2(other, at)), slack);
            };
            const bool crosses = !edge && line.joint == 0U && !reveal();
            const auto from = [&] {
                switch (line.landing) {
                case material_landing_middle:
                    return 0.5F * span;
                case material_landing_ends:
                    return 0.5F * gap;
                case material_landing_joint:
                    return 0.0F;
                }
            };
            const float place = crosses ? at + lead - from() : at;
            const Limit mark{place, index + 1U, crosses};
            const bool before = place <= low + slack || (place < high - slack && place <= point[lane]);
            const bool inside = place > low + slack && place < high - slack;
            const bool used = int(line.axis) == lane && (inside || edge) && (line.least <= 0.0F || span - gap >= line.least);
            return !used ? found
                         : Stretch{
                               before && place >= found.low.place - slack ? mark : found.low,
                               !before && place <= found.high.place + slack ? mark : found.high,
                               found.before + int(inside && before),
                               found.after + int(inside && !before)
                           };
        };
        const Stretch found = fold(Steps<field_rows_limit + 2U>(lane < 2 && !held.divided(lane) ? lines.count : 0U), wall, along);
        const bool open = !metal::isfinite(low) && !metal::isfinite(high);
        const bool single = found.before + found.after == 1 && (found.low.crosses || found.high.crosses);
        return open && single ? wall : found;
    }
};

struct Bond_start {
    uint inside = 1U;
    uint size = 0U;
    uint kind = 0U;
};

struct Bond_module {
    static constexpr constant float slack = 0x1p-15F;

private:
    struct Row_sum {
        float length = 0.0F;
        uint count = 0U;
        float widest = 0.0F;
        uint entry = 0U;
        float change MEANING("Length gained by all its units together at the back") = 0.0F;

        auto laid(const float spread) const -> float { return length + float(count) * spread; }
    };

    struct Row_unit {
        uint entry = 0U;
        uint times MEANING("Times it is laid from here on") = 0U;
        int place = 0;
        float start = 0.0F;
        float span = 0.0F;
        float shift MEANING("Advance of its start at the back") = 0.0F;
        float change MEANING("Length gained by one copy at the back") = 0.0F;

        auto end() const -> float { return start + float(times) * span; }

        auto moved(const float distance, const int places, const float advance) const -> Row_unit { return {entry, times, place + places, start + distance, span, shift + advance, change}; }
    };

    struct Row_end {
        material_division_unit_rows units;
        Row_sum sum MEANING("Units as laid there, less those a slanted corner leaves no room for");
        float own MEANING("Distance the first of them takes at a square corner") = 0.0F;
        float flare MEANING("Distance more it takes at this one") = 0.0F;
        bool given MEANING("The other wall owns it") = false;
    };

    struct Row_setting {
        float spread MEANING("Width of its joints as laid over the first joint");
        float gap MEANING("Width of its joints as laid");
        float lead MEANING("Distance before the first repeat, filled by the end of the one before") = 0.0F;
        int led MEANING("Units standing in it") = 0;
        float scale = 1.0F;
        int turns MEANING("Repeats after which a tile comes round again") = 0;
        Row_unit cut = {};
        float length MEANING("Distance the cut units fill, below 0 where none is cut") = -1.0F;
        int pieces = 0;
    };

    struct Drawn_places {
        int place;
        float pitch;
        float gap;
        float base;
        int places MEANING("Number between two ends that hold them whole, 0 elsewhere");
        int turns MEANING("Number after which a tile comes round again");
    };

public:
    material_bond bond;
    float2 usual MEANING("Joints of the wall between units beside and above each other");
    float3 pitch MEANING("Length, height and depth of a unit, each with the first joint");
    float joint MEANING("Width of that one");
    float2 period;
    float2 closed MEANING("Length and height of whole repeats the period stands for, 0 where the bond runs on");

    auto between(const uint entry, const int lane) const -> material_joint_width { return bond.between(entry, usual, lane); }

    // --- [ROWS]

    static auto shortest_shared(const float first, const float second) -> float {
        const float least = (first + second) * 0x1p-12F;
        const auto divided = [](const uint, const float2 held) { return float2(held.y, metal::abs(held.x - held.y * metal::rint(held.x / held.y))); };
        const float2 divisor = fold(Steps<24U>(), float2(metal::max(first, second), metal::min(first, second)), divided, [&](const float2 held) { return held.y > least; });
        return metal::min(first, second) > 0.0F ? first * safe_div(second, divisor.x) : metal::max(first, second);
    }

    static auto shuffled_entry(const uint index, const uint count, const uint order) -> uint {
        const uint mask = 0xFFFFFFFFU >> metal::clz(metal::max(count, 2U) - 1U);
        const auto mixed = [&](const uint held) {
            const uint first = ((held ^ order) * ((order >> 8U) | 1U)) & mask;
            const uint second = ((first ^ (first >> 1U)) + (order >> 16U)) & mask;
            return (second * ((order >> 20U) | 1U)) & mask;
        };
        return fold(Steps<field_rows_limit>(), mixed(index), [&](const uint, const uint held) { return mixed(held); }, [&](const uint held) { return held >= count; });
    }

    auto spanned(const float3 span, const uint size = 0U) const -> float { return metal::dot(span, size - 1U < bond.sizes.count ? float3(bond.sizes.first[size - 1U].size) + joint : pitch); }

    MEANING("Length in the row at this depth and its change from the face to the back") auto spanned(const material_division_unit unit, const float through = 0.0F) const -> float2 {
        const float front = spanned(float3(unit.span), unit.size);
        const auto tapered = [&] {
            const float back = spanned(float3(unit.back), unit.size);
            return float2(metal::mix(front, back, through), metal::mix(front, back, 1.0F) - front);
        };
        return metal::any(float3(unit.back) != 0.0F) ? tapered() : float2(front, 0.0F);
    }

    auto gaps(const material_bond_drawing drawing) const -> float2 { return float2(between(drawing.perpend, 0).width, between(drawing.bed, drawing.plan != 0U ? 2 : 1).width); }

    auto blocked(const material_division& row) const -> float2 { return pitch.xy - joint + float2(between(row.joint, 0).width, between(row.joint, 1).width); }

    auto squared(const material_bond_drawing drawing) const -> float2 { return float2(spanned(float3(drawing.across)), spanned(float3(drawing.rise))) + gaps(drawing) - joint; }

    auto summed(const material_division_unit_rows row, const float through = 0.0F) const -> Row_sum {
        return fold(Steps<field_rows_limit>(row.count), Row_sum{}, [&](const uint index, const Row_sum held) {
            const material_division_unit unit = row.first[index];
            const uint times = metal::max(unit.count, 1U);
            const float2 sized = spanned(unit, through);
            const bool wider = sized.x > held.widest;
            return Row_sum{held.length + float(times) * sized.x, held.count + times, wider ? sized.x : held.widest, wider ? index : held.entry, held.change + float(times) * sized.y};
        });
    }

    auto met(const material_division_unit_rows row, const float offset, const float spread, const uint order, const float through) const -> Row_unit {
        const auto passed = [&](const uint index, const Row_unit held) {
            const uint entry = order != 0U ? shuffled_entry(index, row.count, order) : index;
            const material_division_unit unit = row.first[entry];
            const float2 sized = spanned(unit, through);
            return Row_unit{entry, metal::max(unit.count, 1U), held.place + int(held.times), held.end(), sized.x + spread, held.shift + float(held.times) * held.change, sized.y};
        };
        const Row_unit held = fold(Steps<field_rows_limit>(row.count), Row_unit{}, passed, [&](const Row_unit previous) { return previous.times == 0U || offset >= previous.end(); });
        const uint copy = metal::min(Steps<material_bond_count>(safe_div(offset - held.start, held.span)).count, metal::max(held.times, 1U) - 1U);
        return with<&Row_unit::times>(held, held.times - copy).moved(float(copy) * held.span, int(copy), float(copy) * held.change);
    }

    [[gnu::always_inline]] auto filled(const Unit_place& held, const uint kind, const uint inside, const uint quarters) const -> Unit_place {
        return by_reference([&]() __attribute__((always_inline)) -> Unit_place {
            return with<&Unit_place::projection, &Unit_place::kind, &Unit_place::inside, &Unit_place::quarters>(
                held, held.projection + row_at(bond.kinds, kind).projection, kind != 0U ? kind : held.kind, inside, quarters);
        });
    }

    auto repeats(const float2 most) const -> float2 {
        const auto over = [&](const int lane) {
            const auto joined = [&](const float held, const float next, const float cycles = 1.0F) {
                const float shared = shortest_shared(held, next * cycles);
                return shared <= most[lane] ? shared : metal::max(held, next);
            };
            const auto drawn = [&](const uint entry, const float held) {
                const material_bond_drawing drawing = bond.drawings.first[entry - 1U];
                const int2 places = drawing.extent();
                const int lifts = drawing.step != 0U ? places.x / int(shared_step(uint2(uint(places.x), drawing.step))) : 1;
                return lane == 0 || drawing.plan == 0U ? joined(held, squared(drawing)[lane] * float(lane == 0 ? places.x : places.y * lifts)) : held;
            };
            const auto divided = [&](const uint index, const float held) {
                const material_division row = bond.divisions.first[index];
                const auto rowed = [&] {
                    const Row_sum units = summed(row.units);
                    const float pace = units.laid(between(row.joint, lane).width - joint);
                    const auto advanced = [&](const uint entry, const float found) {
                        const material_division next = row_at(bond.divisions, row.units.first[entry].inside);
                        const float advance = metal::dot(float3(next.advance), pitch);
                        const float turns = advance != 0.0F ? metal::abs(float(units.count) * safe_div(advance, summed(next.units).length)) : 0.0F;
                        return turns > 0x1p-12F ? joined(found, pace, shortest_shared(1.0F, turns) / turns) : found;
                    };
                    return units.length > 0.0F ? fold(Steps<field_rows_limit>(row.units.count), joined(held, pace), advanced) : held;
                };
                return row.drawing - 1U < bond.drawings.count ? drawn(row.drawing, held) : row.halvings > 0U ? joined(held, 2.0F * blocked(row)[lane]) : int(row.axis) == lane ? rowed() : held;
            };
            const float found = fold(Steps<field_rows_limit>(most[lane] > 0.0F ? bond.divisions.count : 0U), 0.0F, divided);
            return found > 0.0F && bond.diaper - 1U < bond.drawings.count ? drawn(bond.diaper, found) : found;
        };
        return float2(over(0), over(1));
    }

    // --- [UNITS]

    [[gnu::always_inline]] auto rowed(const Unit_place& parent, const material_division& row, const float3 point, const Bond_corners ends_of_wall, const Bond_lines lines, const Row_sum& initial) const
        -> Unit_place {
        return by_reference([&]() __attribute__((always_inline)) -> Unit_place {
            const int lane = int(row.axis);
            const bool outer = !parent.divided(lane);
            const material_joint_width parting = between(row.joint, lane);
            const float stated = parting.width - joint;
            const float2 give = parting.give() + float2(-slack, slack);
            const float least = spanned(float3(row.least));
            const float through = parent.piece.through(lane, point.z);
            const Row_sum again = parent.parted == 0U && initial.count > 0U ? initial : summed(row.units, through);
            const float pace = again.laid(stated);
            const auto fraction = [](const float turns) { return metal::abs(turns - metal::rint(turns)) < 0x1p-12F ? 0.0F : metal::fract(turns); };
            const auto shift = [&] {
                const float3 strayed = float3(row.stray) * (2.0F * unit_draws(cell_words(parent.key)).x - 1.0F);
                return fraction(safe_div(spanned(float3(row.shift) + float3(row.advance) * float(parent.course) + strayed), again.length));
            };
            const auto divided = [&] {
                const float span = spanned(row_at(row.units, 1U), through).x + stated;
                return lines.stretch(lane, point, parent, parting.width, shift() * pace, span, slack);
            };
            const Bond_lines::Stretch stretch = outer && lane < 2 && lines.lines.count > 0U ? divided() : Bond_lines::Stretch{{parent.piece.low[lane]}, {parent.piece.high[lane]}};
            const material_wall_line from_line = row_at(lines.lines, stretch.low.entry);
            const material_wall_line to_line = row_at(lines.lines, stretch.high.entry);
            const auto seam = [&](const Bond_lines::Limit end, const material_wall_line line) { return end.crosses ? uint(row.joint) : line.joint; };
            const uint before_joint = seam(stretch.low, from_line);
            const uint after_joint = seam(stretch.high, to_line);
            const auto room_for = [&](const uint entry) { return entry != 0U ? 0.5F * between(entry, lane).width : 0.0F; };
            const float low = stretch.low.place + room_for(before_joint);
            const float high = stretch.high.place - room_for(after_joint);
            Unit_place held = parent;
            held.piece.low[lane] = low;
            held.piece.high[lane] = high;
            held.nominal.low[lane] = stretch.low.entry != 0U ? stretch.low.place : parent.nominal.low[lane];
            held.nominal.high[lane] = stretch.high.entry != 0U ? stretch.high.place : parent.nominal.high[lane];
            held.low_joints[lane] = stretch.low.entry != 0U ? before_joint : parent.low_joints[lane];
            held.high_joints[lane] = stretch.high.entry != 0U ? after_joint : parent.high_joints[lane];
            const auto corner_at = [&](const Bond_corner end, const bool inside, const material_wall_line line) {
                const Bond_corner stopped = inside ? Bond_corner{} : end;
                return with<&Bond_corner::returns>(stopped, stopped.returns || line.returns != 0U);
            };
            const uint requested = from_line.shared > 0U ? from_line.shared + (uint(parent.course) & 1U) : ends_of_wall.shared;
            const auto across = [&] {
                const Bond_lines::Stretch run = lines.stretch(0, point, parent, 0.0F, 0.0F, 0.0F, slack);
                return Bond_corners{
                    corner_at(ends_of_wall.low, run.before > 0, row_at(lines.lines, run.low.entry)), corner_at(ends_of_wall.high, run.after > 0, row_at(lines.lines, run.high.entry)), requested
                };
            };
            const Bond_corners corners = lane == 1 && lines.lines.count > 0U
                                             ? across()
                                             : Bond_corners{corner_at(ends_of_wall.low, stretch.before > 0, from_line), corner_at(ends_of_wall.high, stretch.after > 0, to_line), requested};
            const material_row_cut cutting = stretch.low.entry != 0U ? from_line.cut : row.cut;
            const float x = metal::clamp(point[lane], low, high);
            const bool2 ends(metal::isfinite(low), metal::isfinite(high));
            const bool both = metal::all(ends);
            const bool mirrors = cutting == material_row_cut_middle;
            const bool back = ends.y && (!ends.x || cutting == material_row_cut_first);
            const float halves = both && mirrors ? 2.0F : 1.0F;

            const auto ended = [&](const bool stands, const Bond_corner corner, const material_division& by, const material_division_unit_rows defaults) -> Row_end {
                const bool meets = lane == 0 && outer;
                const uint named = meets && corner.ending != 0U ? row_named<&material_row_ending::name>(by.endings, corner.ending) : by.endings.count;
                const material_division_unit_rows units = named < by.endings.count ? by.endings.first[named].units : defaults;
                const auto cornered = [&]() -> Row_end {
                    const material_division_unit shared = units.first[0];
                    const float2 sized = spanned(shared, through);
                    const bool given = spanned(float3(shared.around)) > sized.x;
                    const float flare = given ? corner.flare * shared.span[2] * pitch.z : 0.0F;
                    const float beside = units.count > 1U ? spanned(units.first[1], through).x : 0.0F;
                    return {units, flare > 0.0F && beside <= 2.0F * flare ? Row_sum{sized.x + flare, 1U, sized.x, 0U, sized.y} : summed(units, through), sized.x, flare, given};
                };
                return !stands ? Row_end{} : meets && corner.turns != 0U && units.count > 0U ? cornered() : Row_end{units, summed(units, through)};
            };
            const material_division turned = row_at(bond.divisions, held.opposite);
            const material_division other = turned.units.count > 0U && turned.axis == row.axis ? turned : row;
            const Row_end near = ended(ends.x && !stretch.low.crosses, corners.low, row, row.first);
            const Row_end far = ended(ends.y && !stretch.high.crosses, corners.high, other, mirrors ? other.first : other.last);
            const float left = high - low + parting.width - near.sum.laid(stated) - far.sum.laid(stated);
            const float closers = metal::max(float(near.sum.count + far.sum.count) - 1.0F, 1.0F);
            const bool quoined = !both || left >= least || (left >= closers * give.x && left <= closers * give.y);
            const Row_sum begun = quoined ? near.sum : Row_sum{};
            const Row_sum closing = quoined ? far.sum : Row_sum{};
            const float share = (back ? closing.count : begun.count) > 0U || (back ? stretch.high.crosses : stretch.low.crosses) ? 0.0F : shift();

            const auto searched = [&](const float offset, const float spread, const int turns) {
                const float laid = again.laid(spread);
                const int turn = int(metal::floor(offset / laid));
                const int wrapped = wrapped_index(turn, turns);
                const uint order = row.shuffled != 0U ? shading_mixed_word(held.key + 1U + as_type<uint>(wrapped)) | 1U : 0U;
                return met(row.units, metal::max(offset - float(turn) * laid, 0.0F), spread, order, through).moved(float(turn) * laid, wrapped * int(again.count), float(turn) * again.change);
            };

            const auto bounded = [&]() -> Row_setting {
                const auto room = [&](const float spread) { return high - low + joint + spread - begun.laid(spread) - closing.laid(spread); };
                const auto narrowest = [&](const float span) { return least > 0.0F ? least : 0.25F * span; };
                const float whole = room(stated);
                const Row_unit opening = share > 0.0F ? searched(-share * pace, stated, 0) : Row_unit{};
                const float shown = opening.start + opening.span + share * pace;
                const bool sliver = shown < narrowest(opening.span) - slack;
                const float ahead = sliver ? share * pace - shown : share * pace;
                const bool leads = share > 0.0F && ahead > 0.0F && halves * ahead + narrowest(pace / float(again.count)) <= whole + slack;
                const float lead = leads ? ahead : 0.0F;
                const int led = leads ? -opening.place - int(sliver) : 0;

                const float side = whole / halves - lead;
                const Row_unit crossing = searched(metal::max(side, 0.0F), stated, 0);
                const float rest = halves * (side - crossing.start);
                const bool centered = cutting == material_row_cut_ends;
                const bool even = centered || (halves == 1.0F && leads);
                const float times = metal::rint(whole / pace);
                const float taken = metal::rint(rest / crossing.span);
                const int count = int(begun.count + closing.count) + (even ? int(times) * int(again.count) + int(leads) : int(halves) * (crossing.place + led) + int(taken));
                const float growth = (even ? whole - times * pace : rest - taken * crossing.span) / float(metal::max(count - 1, 1));
                const bool fits = count > 0 && !(even && row.shuffled != 0U) && growth >= give.x && growth <= give.y;
                const float grown = fits ? growth : 0.0F;
                const float spread = stated + grown;
                const float opened = lead + grown * float(led);
                const float gap = parting.width + grown;

                const auto parted = [&]() -> Row_setting {
                    const float open_side = room(spread) / halves - opened;
                    const Row_unit natural{crossing.entry, crossing.times, crossing.place, crossing.start + float(crossing.place) * grown, crossing.span + grown, crossing.shift, crossing.change};
                    const float open = halves * (open_side - natural.start);
                    const float widest = again.widest + spread;
                    const float shortest = metal::max(narrowest(natural.span), (float(metal::max(corners.shared, 1U)) - 1.0F) * widest);
                    const bool resumes = fits && !even;
                    const Row_unit cut = !resumes && open > slack && open < shortest - slack ? searched(metal::max(open_side - shortest / halves, 0.0F), spread, 0) : natural;
                    const float length = metal::max(halves * (open_side - cut.start), 0.0F);
                    const int pieces = resumes ? int(taken) : length > slack ? metal::max(int(metal::ceil(length / widest - 0x1p-10F)), int(corners.shared)) : 0;
                    const bool longer = pieces > 0 && length > float(pieces) * (cut.span + slack);
                    return {spread, gap, opened, led, 1.0F, 0, longer ? Row_unit{again.entry, cut.times, cut.place, cut.start, widest, cut.shift, cut.change} : cut, length, pieces};
                };
                const auto balanced = [&]() -> Row_setting {
                    const float start = fits ? opened : pace * fraction(share + 0.5F * (fraction(whole / pace) + 1.0F));
                    return {spread, gap, start, start > 0.0F ? int(again.count) : 0};
                };
                return centered ? balanced() : parted();
            };

            const auto comes_round = [&]() -> Row_setting {
                const float turns = metal::max(metal::rint(closed[lane] / pace), 1.0F);
                const float grown = metal::clamp((period[lane] / turns - pace) / float(again.count), parting.give().x, parting.give().y);
                const float laid = pace + float(again.count) * grown;
                return {stated + grown, parting.width + grown, share * laid, int(again.count), period[lane] / (turns * laid), int(turns)};
            };

            const bool endless = again.length <= 0.0F;
            const bool closes = !metal::any(ends) && lane < 2 && closed[lane & 1] > 0.0F;
            const auto stood = [&]() -> Row_setting { return {stated, parting.width, endless ? 0.0F : share * pace, endless ? 0 : int(again.count)}; };
            const Row_setting set = endless ? stood() : both ? bounded() : closes ? comes_round() : stood();

            const float half_gap = 0.5F * set.gap;
            const float opening = begun.laid(set.spread);
            const float closure = closing.laid(set.spread);
            const bool early = ends.x && x - low + half_gap < opening;
            const bool late = !early && ends.y && high - x + half_gap < closure;
            const bool repeated = !early && !late;
            const float from = (ends.x ? low + opening : 0.0F) + set.lead * set.scale;
            const float till = high - closure - set.lead;
            const float reached = (back ? till - x : x - from) + half_gap;
            const bool past = set.length >= 0.0F && reached >= set.cut.start;
            const bool cuts = repeated && past && set.pieces > 0 && reached < set.cut.start + set.length;
            const bool mirrored = late || (repeated && (back || (halves > 1.0F && past && !cuts)));
            const float base = early ? low : late ? high : mirrored ? till : from;
            const float offset = metal::max(((mirrored ? base - x : x - base) + half_gap) / set.scale, repeated ? -INFINITY : 0.0F);
            const float cut_share = set.length / float(metal::max(set.pieces, 1));
            const auto cut = [&] {
                const int piece = metal::min(int((reached - set.cut.start) / cut_share), set.pieces - 1);
                return set.cut.moved(float(piece) * cut_share, piece, 0.0F);
            };
            const Row_end end = late ? far : near;
            const float edge = end.own + set.spread + end.flare;
            const bool shares = !repeated && end.given && offset < edge;
            const auto once = [&] {
                const Row_unit laid = met(end.units, shares ? 0.0F : metal::max(offset, end.given ? end.own + set.spread : 0.0F), set.spread, 0U, through);
                const float joint_flare = set.gap * (late ? corners.high.flare : corners.low.flare);
                return shares ? Row_unit{laid.entry, laid.times, laid.place, 0.0F, end.flare > 0.0F ? edge - joint_flare : edge, 0.0F, laid.change} : laid;
            };
            const float farthest = spanned(float3(row.scatter));
            const float spacing = 2.0F * row.side_lap;
            const float step = set.turns > 0 && spacing > 0.0F ? period[lane] / shading_pattern_repeat_count(closed[lane] / spacing) : spacing;
            const float phase = float(uint(held.course) & 1U) * (0.5F * step);
            const auto astray = [&](const int place, const float at) {
                const bool fixed = (ends.x && at <= slack) || (set.length >= 0.0F && at >= set.cut.start - slack);
                const uint own = shading_mixed_word(held.key + as_type<uint>(wrapped_index(place, set.turns * int(again.count))));
                const float stray = farthest > 0.0F ? farthest * (2.0F * unit_draws(cell_words(own)).y - 1.0F) : 0.0F;
                const auto lapped = [&] {
                    const float middle = base + (mirrored ? -1.0F : 1.0F) * (at * set.scale - half_gap);
                    const float moved = middle + (mirrored ? -stray : stray);
                    const float aligned = phase + step * metal::floor((moved - phase) / step + 0.5F);
                    return (mirrored ? middle - aligned : aligned - middle) / set.scale;
                };
                return fixed ? 0.0F : row.side_lap > 0.0F ? lapped() : stray;
            };
            const auto scattered = [&] {
                const auto unsnapped = [&] {
                    const float threshold = phase + step * (metal::floor((x - phase) / step) + 0.5F);
                    return metal::nextafter((threshold - base + half_gap) / set.scale, -INFINITY);
                };
                const float probe = farthest > 0.0F || metal::any(ends) ? offset : unsnapped();
                const Row_unit found = searched(probe, set.spread, set.turns);
                const float ended_at = found.start + found.span;
                const bool earlier = offset < found.start + astray(found.place, found.start);
                const bool later = offset >= ended_at + astray(found.place + 1, ended_at);
                return earlier || later ? searched(earlier ? found.start - slack : ended_at + slack, set.spread, set.turns) : found;
            };
            const Row_unit unit = cuts ? cut() : !repeated ? once() : endless ? Row_unit{} : farthest > 0.0F || row.side_lap > 0.0F ? scattered() : searched(offset, set.spread, set.turns);
            const bool strays = repeated && !cuts && !endless;
            const float2 strayed(strays ? astray(unit.place, unit.start) : 0.0F, strays ? astray(unit.place + 1, unit.start + unit.span) : 0.0F);
            const int before = repeated ? int(mirrored ? closing.count : begun.count) + set.led : 0;
            const int place = mirrored ? -1 - (unit.place + before) : unit.place + before;
            const bool beside = !repeated && !shares && end.flare > 0.0F;
            const float2 between_ends(ends.x ? low + opening : low, ends.y ? high - closure : high);
            const float2 beside_corner(beside && !mirrored ? metal::max(low, base + edge) : low, beside && mirrored ? metal::min(high, base - edge) : high);
            const float2 limits = repeated ? between_ends : beside_corner;
            const auto edges = [&](const float span) {
                const float2 reach = (float2(unit.start, unit.start + span) + strayed) * set.scale - float2(0.0F, set.gap);
                return repeated && endless ? limits : mirrored ? base - reach.yx : base + reach;
            };
            const float2 seen = edges(cuts ? cut_share : unit.span);
            const bool returns = repeated && lane == 1 && (corners.low.returns || corners.high.returns) && row.units.count > 0U;
            const material_division_unit own = row_at(repeated ? row.units : end.units, unit.entry + 1U);
            const auto following = [&](const uint entry) { return (entry + 1U) % row.units.count; };
            const auto unlike = [&](const uint entry) { return row.units.first[entry].kind != own.kind || metal::abs(spanned(row.units.first[entry]).x - spanned(own).x) > slack; };
            const auto partner = [&] { return fold(Steps<field_rows_limit>(row.units.count), following(unit.entry), [&](const uint, const uint entry) { return following(entry); }, unlike); };
            const material_division_unit next_course = returns && unit.times == 1U ? row_at(row.units, partner() + 1U) : own;
            const material_division_unit laid = corners.low.returns ? next_course : own;
            Unit_place next = held.cut(lane, edges(unit.span), float2(metal::max(seen.x, limits.x), metal::min(seen.y, limits.y)), set.gap, row.joint, place);
            const int position = place < 0 ? (stretch.after > 0 ? stretch.before + 1 : 0) : stretch.before;
            next.address[lane] += position * int(material_bond_count);
            next.key = position != 0 ? shading_mixed_word(held.key + as_type<uint>(next.address[lane])) : next.key;
            next.taper = metal::abs(laid.taper) > 0.0F ? laid.taper : held.taper;
            next.covered = laid.head_lap > 0.0F ? next.whole.high[1] - next.whole.low[1] + laid.head_lap + laid.peg : held.covered;
            next.projection += row.corbel * float(place + 1);
            next.course += int(returns && corners.low.returns);
            next.opposite = corners.low.returns != corners.high.returns ? (corners.high.returns ? next_course : own).inside : 0U;
            next.size = laid.size != 0U ? laid.size : held.size;
            next.turned = shares ? 1U + uint(late) : held.turned;
            const auto splayed = [&] {
                const float2 sides = lane == 0 ? held.splay.xy : held.splay.zw;
                const float2 room = repeated ? sides - float2(begun.change, closing.change) : sides;
                const float anchor = mirrored ? room.y : room.x;
                const auto shared_cut = [&] {
                    const float change = (room.x + room.y - halves * set.cut.shift) / float(set.pieces);
                    const float advance = set.cut.shift + float(unit.place - set.cut.place) * change - anchor;
                    return float2(-advance, advance + change);
                };
                const float advance = unit.shift * set.scale - anchor;
                const float2 gain = cuts ? shared_cut() : float2(-advance, advance + unit.change * set.scale);
                const float2 outward = repeated && endless ? room : mirrored ? gain.yx : gain;
                return lane == 0 ? float4(outward, held.splay.zw) : float4(held.splay.xy, outward);
            };
            next.splay = lane == 2 ? held.splay : splayed();
            return filled(next, laid.kind, laid.inside, laid.quarters);
        });
    }

    [[gnu::always_inline]] auto halved(const Unit_place& held, const material_division& row, const float3 point) const -> Unit_place {
        return by_reference([&]() __attribute__((always_inline)) -> Unit_place {
            struct Part {
                float4 box;
                uint path MEANING("A bit for each halving, set where the part lies beyond the cut");
            };

            const float2 stated = blocked(row);
            const float2 gap = stated - pitch.xy + joint;
            const float2 turns = metal::rint(safe_div(closed, stated));
            const float2 module = metal::select(stated, period / metal::max(turns, 1.0F), turns > 0.0F);
            const float2 low = float3(held.piece.low).xy;
            const float2 start = metal::select(float2(0.0F), low, metal::isfinite(low));
            const float2 place = metal::clamp(point.xy, low, float3(held.piece.high).xy) - start;
            const float2 scatter = float3(row.scatter).xy;
            const auto wrapped = [&](const int2 site) { return int2(wrapped_index(site.x, int(turns.x)), wrapped_index(site.y, int(turns.y))); };
            const auto draws = [&](const int2 site, const uint stream) { return unit_draws(int4(wrapped(site), int(stream), 0), held.key).xy; };
            const auto block = [&](const int2 cell) {
                const int odd = (cell.x + cell.y) & 1;
                const auto crossing = [&](const int x, const int y) { return (float2(cell + int2(x, y)) + scatter * (2.0F * draws(cell + int2(x, y), 0U) - 1.0F)) * module; };
                return float4(crossing(0, 1 - odd).x, crossing(odd, 0).y, crossing(1, odd).x, crossing(1 - odd, 1).y);
            };
            const auto beside = [&](const int2 cell) {
                const float4 own = block(cell);
                const int2 way = int2(place >= own.zw) - int2(place < own.xy);
                return way.x != 0 ? int2(way.x, 0) : int2(0, way.y);
            };
            const int2 cell =
                fold(Steps<6U>(), int2(metal::floor(place / module)), [&](const uint, const int2 near) { return near + beside(near); }, [&](const int2 near) { return metal::any(beside(near) != 0); });
            const auto parted = [&](const uint level, const Part whole) {
                const float2 size = whole.box.zw - whole.box.xy;
                const int axis = size.x >= size.y ? 0 : 1;
                const float2 draw = draws(cell, 1U + (1U << level) + whole.path);
                const float line = whole.box[axis] + size[axis] * (0.5F + 0.5F * scatter[axis] * (2.0F * draw.y - 1.0F));
                const bool beyond = place[axis] >= line;
                Part half_block{whole.box, whole.path | (uint(beyond) << level)};
                half_block.box[beyond ? axis : axis + 2] = line;
                return draw.x < 1.0F - safe_div(size[1 - axis], size[axis]) ? half_block : whole;
            };
            const Part part = fold(Steps<material_bond_halvings>(row.halvings), Part{block(cell), 0U}, parted);
            const int2 own = wrapped(cell);
            const auto cut = [&](const Unit_place& found, const int lane) __attribute__((always_inline)) {
                const float2 clay = float2(part.box[lane], part.box[lane + 2]) + start[lane] + 0.5F * float2(gap[lane], -gap[lane]);
                return found.cut(lane, clay, float2(held.piece.low[lane], held.piece.high[lane]), gap[lane], row.joint, own[lane]);
            };
            Unit_place next = cut(cut(held, 0), 1);
            next.address[2] = next.address[2] * (1 << int(material_bond_halvings)) + int(part.path);
            next.key = shading_mixed_word(next.key + part.path);
            next.parted |= 1U << 2U;
            const material_division_unit laid = row_at(row.units, 1U);
            return filled(next, laid.kind, laid.inside, laid.quarters);
        });
    }

    [[gnu::always_inline]] auto drawn(const Unit_place& held, const material_division& row, const float3 point) const -> Unit_place {
        return by_reference([&]() __attribute__((always_inline)) -> Unit_place {
            const material_bond_drawing drawing = bond.drawings.first[row.drawing - 1U];
            const int2 lanes(0, drawing.plan != 0U ? 2 : 1);
            const int2 extent = drawing.extent();
            const float2 squares = squared(drawing);
            const bool rigid = fold(Steps<field_rows_limit>(drawing.letters.count), false, [&](const uint index, const bool found) {
                return found || (drawing.letters.first[index].joined != material_joining_none && drawing.letters.first[index].inside == 0U);
            });
            const auto placed = [&](const int side, const uint entry, const float shift) -> Drawn_places {
                const int lane = lanes[side];
                const float low = held.piece.low[lane];
                const float high = held.piece.high[lane];
                const bool2 ends(metal::isfinite(low), metal::isfinite(high));
                const bool both = metal::all(ends);
                const material_joint_width parting = between(entry, lane);
                const float2 give = parting.give() * float(!rigid);
                const float stated = squares[side];
                const float room = both ? high - low + parting.width : stated;
                const float count = metal::max(metal::rint(room / stated), 1.0F);
                const float growth = (room - count * stated) / metal::max(count - 1.0F, 1.0F);
                const bool whole = both && shift == 0.0F && growth >= give.x - slack && growth <= give.y + slack;
                const float turns = !metal::any(ends) && lane < 2 && closed[lane & 1] > 0.0F ? metal::max(metal::rint(closed[lane & 1] / stated), 1.0F) : 0.0F;
                const float spacing = whole ? stated + growth : turns > 0.0F ? period[lane & 1] / turns : stated;
                const float gap = parting.width + (whole ? growth : metal::clamp(spacing - stated, give.x, give.y));
                const float spare = whole || row.cut == material_row_cut_last ? 0.0F : (row.cut == material_row_cut_first ? 1.0F : 0.5F) * (room - metal::floor(room / stated) * stated);
                const float base = (ends.x ? low + spare : ends.y ? high + parting.width : 0.0F) + shift;
                return {int(metal::floor((metal::clamp(point[lane], low, high) - base + 0.5F * gap) / spacing)), spacing, gap, base, whole ? int(count) : 0, int(turns)};
            };
            const Drawn_places grids[2] = {placed(0, drawing.perpend, spanned(float3(row.shift) + float3(row.advance) * float(held.course))), placed(1, drawing.bed, 0.0F)};
            const int2 place(grids[0].place, grids[1].place);
            const uint own = drawing.letter(place);
            const material_bond_letter letter = row_at(drawing.letters, own);
            const int2 whole(extent.x, extent.y * (drawing.step != 0U ? extent.x : 1));
            const auto parted = [&](const Unit_place& found, const int side, const uint seam) __attribute__((always_inline)) {
                const Drawn_places grid = grids[side];
                const int2 one(int(side == 0), int(side == 1));
                const auto joined = [&](const int way) {
                    const auto next = [&](const int passed) { return place + one * way * (passed + 1); };
                    const auto same = [&](const int passed) { return (grid.places == 0 || (next(passed)[side] >= 0 && next(passed)[side] < grid.places)) && drawing.letter(next(passed)) == own; };
                    const bool joins = ((uint(letter.joined) >> uint(side)) & 1U) != 0U;
                    return fold(Steps<field_rows_limit>(joins ? uint(grid.places > 0 ? grid.places : whole[side]) - 1U : 0U), 0, [](const uint, const int passed) { return passed + 1; }, same);
                };
                const int before = joined(-1);
                const int after = joined(1);
                const int longest = int(letter.longest);
                const bool unbroken = grid.places == 0 && whole[side] > 1 && before + after + 1 >= whole[side];
                const bool endless = unbroken && longest == 0;
                const int behind = longest == 0 ? before : wrapped_index(unbroken ? place[side] : before, longest);
                const int ahead = longest == 0 ? after : metal::min(longest - 1 - behind, unbroken ? longest : after);
                const float2 limits(held.piece.low[lanes[side]], held.piece.high[lanes[side]]);
                const float2 clay(grid.base + float(place[side] - behind) * grid.pitch, grid.base + float(place[side] + ahead + 1) * grid.pitch - grid.gap);
                return found.cut(lanes[side], endless ? limits : clay, limits, grid.gap, seam, endless ? 0 : wrapped_index(place[side] - behind, grid.turns));
            };
            return filled(parted(parted(held, 0, drawing.perpend), 1, drawing.bed), letter.kind, letter.inside, letter.quarters);
        });
    }

    [[gnu::always_inline]] auto at(const float3 point, const Unit_box wall, const Bond_corners corners, const Bond_start first, const Row_sum& initial, const Bond_lines lines = {}) const
        -> Unit_place {
        return by_reference([&]() __attribute__((always_inline)) -> Unit_place {
            const auto divided = [&](const uint, const Unit_place& held) __attribute__((always_inline)) {
                const material_division row = bond.divisions.first[held.inside - 1U];
                return row.drawing - 1U < bond.drawings.count ? drawn(held, row, point) : row.halvings > 0U ? halved(held, row, point) : rowed(held, row, point, corners, lines, initial);
            };
            const Unit_place start{
                .whole = wall, .piece = wall, .nominal = wall, .kind = first.kind, .size = first.size, .projection = row_at(bond.kinds, first.kind).projection, .inside = first.inside
            };
            const Unit_place found = fold(Steps<material_bond_depth>(), start, divided, [&](const Unit_place& held) { return held.inside - 1U < bond.divisions.count; });
            const auto patterned = [&]() __attribute__((always_inline)) {
                const material_bond_drawing drawing = bond.drawings.first[bond.diaper - 1U];
                const float2 squares = squared(drawing) * metal::select(float2(1.0F), safe_div(period, closed), closed > 0.0F);
                const float2 middle = 0.5F * (float3(found.whole.low).xy + float3(found.whole.high).xy);
                const material_bond_letter letter = row_at(drawing.letters, drawing.letter(int2(metal::floor((middle + 0.5F * gaps(drawing)) / squares))));
                const bool changes = letter.kind != 0U && (letter.instead == 0U || letter.instead == found.kind);
                const float projection = found.projection + row_at(bond.kinds, letter.kind).projection - row_at(bond.kinds, found.kind).projection;
                return changes ? with<&Unit_place::kind, &Unit_place::projection>(found, letter.kind, projection) : found;
            };
            const bool bounded = metal::all(metal::isfinite(float3(found.whole.low).xy + float3(found.whole.high).xy));
            return bounded && bond.diaper - 1U < bond.drawings.count ? patterned() : found;
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [KINDS]

MEANING("Distance the face of a unit turned about its height lies behind its arris, at a place counted from its middle") static inline auto arris_fall(
    const float turn, const Dual<2> along, const float half_extent) -> Dual<2> {
    const float rise = metal::tan(metal::abs(turn));
    const Dual<2> beyond = along * metal::copysign(1.0F, turn) + half_extent * metal::cos(2.0F * turn);
    return turn != 0.0F ? max(beyond * rise, beyond * (-1.0F / rise)) : Dual<2>();
}

// --- [DRAWINGS]

inline auto material_bond_drawing::letter(const int2 place) const -> uint {
    const int2 size = extent();
    const int2 held = Repeating_lattice::homeward<int>(place, int2(size.x, 0), int2(int(step), size.y));
    return row_at(marks, uint((size.y - 1 - held.y) * size.x + held.x) + 1U).letter;
}

// --- [BONDS]

[[gnu::always_inline]] inline auto material_bond::module(const float3 size, const float2 joint, const Pattern_period period) const -> Bond_module {
    const float first = between(1U, joint).width;
    const Bond_module stated{*this, joint, size + first, first, period.length, 0.0F};
    const float2 lengths = stated.repeats(1.5F * period.length);
    return with<&Bond_module::closed>(stated, Lattice_repeat::fitted(period, lengths).count * lengths);
}

MEANING("Folds over each unit a window crosses, once, course by course from its lower corner. Clamp the window to its wall first") template <typename State, typename Look, typename Visit>
[[gnu::always_inline]] static inline auto units_swept(const float3 low, const float3 high, const int2 lanes, const State start, const Look look, const Visit visit) -> State {
    constexpr uint most = 1024U;

    struct Sweep {
        State state;
        float3 at;
        float before MEANING("Level of the line before this one, which met every unit that reaches down to it");
        float next;
    };

    const auto seen = [&](const float3 point) { return float2(point[lanes.x], point[lanes.y]); };
    const auto stepped = [&](const uint, const Sweep& held) __attribute__((always_inline)) {
        const Unit_place unit = look(held.at);
        const float2 edge = metal::max(seen(held.at), seen(float3(unit.nominal.high)));
        const float2 moved = edge + Bond_module::slack;
        const float2 beyond = metal::all(moved > edge) ? moved : metal::max(moved, metal::nextafter(edge, float2(INFINITY)));
        const float above = metal::min(held.next, beyond.y);
        const bool ends = beyond.x > high[lanes.x];
        const float level = held.at[lanes.y];
        float3 at = held.at;
        at[lanes.x] = ends ? low[lanes.x] : beyond.x;
        at[lanes.y] = ends ? above : level;
        const bool fresh = (held.at[lanes.x] == low[lanes.x] || unit.nominal.high[lanes.x] > held.at[lanes.x]) && (metal::isinf(held.before) || unit.nominal.low[lanes.y] > held.before);
        return Sweep{fresh ? visit(held.state, unit) : held.state, at, ends ? level : held.before, ends ? INFINITY : above};
    };
    return fold(Steps<most>(), Sweep{start, low, -INFINITY, INFINITY}, stepped, [&](const Sweep& held) __attribute__((always_inline)) { return held.at[lanes.y] <= high[lanes.y]; }).state;
}

#endif
