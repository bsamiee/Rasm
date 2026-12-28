#pragma once

#include "graphics/shading/fields/rows.h" // IWYU pragma: export
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_bond_depth = 6, material_bond_count = 4096 };

#ifdef __METAL_VERSION__
constexpr constant float bond_slack = 0x1p-15F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) material_axis : uint32_t {
    material_axis_up MEANING("Courses, one above another"),
    material_axis_along MEANING("Units of a course"),
    material_axis_through MEANING("Leaves of the wall, from its face inward")
} material_axis;

typedef enum __attribute__((enum_extensibility(closed))) material_row_cut : uint32_t {
    material_row_cut_last MEANING("At its last end, the row set out from its first"),
    material_row_cut_middle MEANING("In its middle, the row set out from both ends alike. The last end mirrors the first"),
    material_row_cut_first MEANING("At its first end, the row set out from its last"),
    material_row_cut_ends MEANING("Alike at both ends and never under half a unit, the row set out from its middle")
} material_row_cut;

typedef enum __attribute__((enum_extensibility(closed))) material_joining : uint32_t {
    material_joining_none MEANING("Each place is a piece of its own"),
    material_joining_along MEANING("Places beside each other are one piece"),
    material_joining_up MEANING("Places above each other are one piece"),
    material_joining_both MEANING("Places touching each other are one piece")
} material_joining;

// --- [UNITS]

typedef struct material_lot {
    uint32_t name WORD("Name a kiln, a dye or a quarry finds the lot by");
    float share SHARE("Units that come from it");
} material_lot;

ROWS(material_lot);

typedef struct material_unit_kind {
    uint32_t name WORD("Name a glaze, a finish or a kiln finds the kind by");
    float projection PARAMETER(parameter_unit_meter, -0.5F, 0.5F, "Distance its face stands proud of the wall line, set back below 0") USUAL(-0.02F, 0.03F);
    uint32_t vacant PARAMETER(parameter_unit_one, 0, 1, "1 where nothing is laid and the place stays open, as a cavity or a pierced wall");
    float turn PARAMETER(parameter_unit_radian, -1.5708F, 1.5708F, "Turn of the piece about its height, as a brick set cornerwise in a dogtooth course") USUAL(0.0F, 0.7854F);
    material_lot_rows lots MEANING("Lots it comes from, those of the layout where none is stated");
} material_unit_kind;

ROWS(material_unit_kind);

typedef struct material_unit_size {
    packed_float3 size PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Finished length, height and depth of a unit laid beside those of the wall");
} material_unit_size;

ROWS(material_unit_size);

typedef struct material_joint_width {
    uint32_t name WORD("Name a pointing finds the joint by");
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Width of the gap between two units") USUAL(0.0F, 0.02F);
    float least PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Narrowest it may become where a row has to end on a line") USUAL(0.0F, 0.02F);
    float most PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Widest it may become there") USUAL(0.0F, 0.02F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth of the gap where nothing fills it") USUAL(0.002F, 0.05F);
} material_joint_width;

ROWS(material_joint_width);

// --- [ROWS]

typedef struct material_division_unit {
    packed_float3 span PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Lengths, heights and depths of a unit it takes along the axis, each with its joint, 0 for all that is left");
    packed_float3 around PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Lengths, heights and depths it shows on the other wall where it is laid first at a corner, 0 where it ends with its own depth");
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

typedef struct material_division {
    material_division_unit_rows first MEANING("Units laid once where the row begins, as a quoin header and its closer. Without a first end they drop out");
    material_division_unit_rows units MEANING("Units laid again and again, in order");
    material_division_unit_rows last MEANING("Units laid once where the row ends");
    material_row_ending_rows endings MEANING("Units laid in place of those where the end of a wall names them");
    material_axis axis;
    material_row_cut cut MEANING("Where a row is cut that its joints cannot bring out whole");
    uint32_t joint ENTRY("joints", "Joint between its units, as bed or perpend");
    uint32_t drawing ENTRY("drawings", "Drawing that divides the face in place of a row");
    packed_float3 shift PARAMETER(parameter_unit_one, -64.0F, 64.0F, "Lengths, heights and depths the row starts at, where no unit is laid first");
    packed_float3 advance PARAMETER(parameter_unit_one, -64.0F, 64.0F, "Further shift with each course or place of the division around it");
    packed_float3 stray PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Largest further shift drawn for each course, either way") USUAL(0.0F, 0.5F);
    packed_float3 least PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Narrowest piece a cut may leave, a narrower one sharing with the unit beside it, 0 for a quarter of a unit") USUAL(0.0F, 0.5F);
    uint32_t shuffled PARAMETER(parameter_unit_one, 0, 1, "1 to lay the units of each repeat in an order of its own, as in wild bond or boards of mixed length");
    uint32_t reserved;
#ifdef __METAL_VERSION__
    auto lane() const -> int {
        switch (axis) {
        case material_axis_up:
            return 1;
        case material_axis_along:
            return 0;
        case material_axis_through:
            return 2;
        }
    }

    auto margin() const -> float {
        switch (cut) {
        case material_row_cut_last:
            return 0.0F;
        case material_row_cut_first:
            return 1.0F;
        case material_row_cut_middle:
        case material_row_cut_ends:
            return 0.5F;
        }
    }
#endif
} material_division;

ROWS(material_division);

// --- [DRAWINGS]

typedef struct material_bond_letter {
    uint32_t kind ENTRY("kinds", "Kind of unit the letter stands for");
    uint32_t inside ENTRY("divisions", "Division its inside follows, as the ground between glazed bricks, none for one whole unit");
    uint32_t quarters PARAMETER(parameter_unit_one, 0, 3, "Quarter turns of the piece in its place");
    material_joining joined;
    uint32_t instead ENTRY("kinds", "Kind the letter takes the place of in a diaper, any where none is stated");
} material_bond_letter;

ROWS(material_bond_letter);

typedef struct material_bond_mark {
    uint32_t letter ENTRY("letters", "Letter in this place");
} material_bond_mark;

ROWS(material_bond_mark);

typedef struct material_bond_drawing {
    material_bond_letter_rows letters MEANING("Pieces the letters of the drawing stand for");
    material_bond_mark_rows marks MEANING("Places as the drawing is seen, from its top course down and each course from left to right");
    uint32_t columns PARAMETER(parameter_unit_one, 1, material_bond_count, "Places in one course of the drawing");
    uint32_t step PARAMETER(parameter_unit_one, 0, material_bond_count, "Places it moves to the right each time it repeats upward, as a diagonal");
    packed_float3 across PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Lengths, heights and depths of a unit one place takes along the wall");
    packed_float3 rise PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Lengths, heights and depths of a unit one place takes up the wall");
    uint32_t perpend ENTRY("joints", "Joint between places beside each other");
    uint32_t bed ENTRY("joints", "Joint between places above each other");
#ifdef __METAL_VERSION__
    auto extent() const -> int2 { return metal::max(int2(int(columns), int(marks.count / metal::max(columns, 1U))), 1); }

    auto letter(const int2 place) const -> uint;
#endif
} material_bond_drawing;

ROWS(material_bond_drawing);

// --- [BONDS]

#ifdef __METAL_VERSION__

struct Bond_corner {
    uint ending MEANING("Name of the ending the rows take there, 0 for the units they lay first and last") = 0U;
    uint turns MEANING("1 where another wall meets this one there") = 0U;
    float flare MEANING("Longer a depth shows on a wall that is not square to the other: 1 over the sine of the angle between their faces, less 1") = 0.0F;
};

struct Bond_corners {
    Bond_corner low;
    Bond_corner high;
    int course MEANING("Courses the pattern is moved on by, 1 on one of two walls that meet, so each runs through in turn") = 0;
};

#endif

typedef struct material_bond {
    material_unit_kind_rows kinds MEANING("Kinds of unit the bond lays");
    material_unit_size_rows sizes MEANING("Sizes laid beside those of the wall, as Roman brick beside standard");

    material_bond_drawing_rows drawings MEANING("Drawings on squared paper, as hazarbaf, mu'aqqali or herringbone");
    material_division_rows divisions MEANING("The first divides the whole wall, and units name the ones inside them. None leaves one undivided piece");
    uint32_t diaper ENTRY("drawings", "Drawing laid over the bond, which picks the kind of each unit whose middle it covers, as burnt headers in lozenges");
    uint32_t reserved;
#ifdef __METAL_VERSION__

    auto spanned(const float3 span, const uint size, const struct Bond_module module) const -> float;
    auto squared(const material_bond_drawing drawing, const struct Bond_module module) const -> float2;
    auto summed(const material_division_unit_rows row, const struct Bond_module module) const -> struct Row_sum;
    auto met(const material_division_unit_rows row, const float offset, const struct Bond_module module, const float spread, const uint order) const -> struct Row_unit;

    auto repeated(const struct Bond_module module, const float most, const int lane) const -> float2;
    auto repeats(const float3 size, const material_joint_width_rows joints, const float2 most) const -> float2;
    auto module(const float3 size, const material_joint_width_rows joints, const Pattern_period period) const -> struct Bond_module;
    auto smallest(const struct Bond_module module, const struct Unit_box wall) const -> float3;

    auto at(const float3 point, const struct Unit_box wall, const struct Bond_module module, const Bond_corners corners = {}) const -> struct Unit_place;
#endif
} material_bond;

static_assert(sizeof(material_unit_kind) == 32U && sizeof(material_joint_width) == 20U && sizeof(material_division_unit) == 44U && sizeof(material_row_ending) == 24U);
static_assert(sizeof(material_division) == 136U && sizeof(material_bond_letter) == 20U && sizeof(material_bond_drawing) == 72U && sizeof(material_bond) == 72U);

#ifdef __METAL_VERSION__

struct Unit_box {
    metal::packed_float3 low;
    metal::packed_float3 high;
};

struct Unit_place {
    Unit_box whole MEANING("Finished clay of the whole unit, joints taken off");
    Unit_box piece MEANING("What cuts by the wall, a panel or the setting out left of it");
    metal::packed_int3 address MEANING("Place along its course, course and leaf, which names one unit"){0, 0, 0};
    uint key = 0U;
    uint kind = 0U;
    uint quarters = 0U;
    uint size MEANING("Entry of the sizes it was laid with, 0 for the unit of the wall") = 0U;
    uint turned MEANING("End of its course where it belongs to the wall that meets this one, 1 the first and 2 the last, 0 where it is its own") = 0U;
    metal::packed_uint3 low_joints MEANING("Joint on each lower side, none where the wall ends"){0U, 0U, 0U};
    metal::packed_uint3 high_joints{0U, 0U, 0U};
};

struct Bond_module {
    material_joint_width_rows joints MEANING("Joints of the wall. Lengths, heights and depths count the first");
    float3 pitch MEANING("Length, height and depth of a unit, each with the first joint");
    float joint;
    float2 period;
    float2 closed MEANING("Length and height of whole repeats the period stands for, 0 where the bond runs on");

    static auto stated(const float3 size, const material_joint_width_rows joints, const float2 period) -> Bond_module {
        const float first = joints.count > 0U ? joints.first[0].width : 0.0F;
        return {joints, size + first, first, period, 0.0F};
    }

    auto jointed(const uint entry) const -> material_joint_width { return entry - 1U < joints.count ? joints.first[entry - 1U] : material_joint_width{}; }
};

struct Row_sum {
    float length = 0.0F;
    uint count = 0U;
    float widest = 0.0F;
    uint entry = 0U;

    auto laid(const float spread) const -> float { return length + float(count) * spread; }
};

struct Row_unit {
    uint entry = 0U;
    uint times = 0U;
    int place = 0;
    float start = 0.0F;
    float span = 0.0F;

    auto end() const -> float { return start + float(times) * span; }

    auto moved(const float distance, const int places) const -> Row_unit { return {entry, times, place + places, start + distance, span}; }
};

struct Row_end {
    material_division_unit_rows units;
    Row_sum sum MEANING("Units as laid there, less those a slanted corner leaves no room for");
    float own = 0.0F MEANING("Distance the first of them takes at a square corner");
    float flare = 0.0F MEANING("Distance more it takes at this one");
    bool given = false MEANING("The other wall owns it");
};

struct Row_setting {
    float spread MEANING("Width of its joints as laid over the first joint");
    float gap MEANING("Width of its joints as laid");
    float lead = 0.0F MEANING("Distance before the first repeat, filled by the end of the one before");
    int led = 0 MEANING("Units standing in it");
    float scale = 1.0F;
    int turns = 0 MEANING("Repeats after which a tile comes round again");
    Row_unit cut = {};
    float length = -1.0F MEANING("Distance the cut units fill, below 0 where none is cut");
    int pieces = 0;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto shortest_shared(const float first, const float second) -> float {
    const float least = (first + second) * 0x1p-12F;
    const auto divided = [](const uint, const float2 held) { return float2(held.y, metal::abs(held.x - held.y * metal::rint(held.x / held.y))); };
    const float2 divisor = fold(Steps<24U>(), float2(metal::max(first, second), metal::min(first, second)), divided, [&](const float2 held) { return held.y > least; });
    return metal::min(first, second) > 0.0F ? first * safe_div(second, divisor.x) : metal::max(first, second);
}

static inline auto shuffled_entry(const uint index, const uint count, const uint order) -> uint {
    const uint mask = 0xFFFFFFFFU >> metal::clz(metal::max(count, 2U) - 1U);
    const auto mixed = [&](const uint held) {
        const uint first = ((held ^ order) * ((order >> 8U) | 1U)) & mask;
        const uint second = ((first ^ (first >> 1U)) + (order >> 16U)) & mask;
        return (second * ((order >> 20U) | 1U)) & mask;
    };
    return fold(Steps<field_rows_limit>(), mixed(index), [&](const uint, const uint held) { return mixed(held); }, [&](const uint held) { return held >= count; });
}

// --- [ROWS]

inline auto material_bond::spanned(const float3 span, const uint size, const Bond_module module) const -> float {
    return metal::dot(span, size - 1U < sizes.count ? float3(sizes.first[size - 1U].size) + module.joint : module.pitch);
}

inline auto material_bond::squared(const material_bond_drawing drawing, const Bond_module module) const -> float2 {
    const float2 joints(module.jointed(drawing.perpend).width, module.jointed(drawing.bed).width);
    return float2(spanned(float3(drawing.across), 0U, module), spanned(float3(drawing.rise), 0U, module)) + joints - module.joint;
}

inline auto material_bond::summed(const material_division_unit_rows row, const Bond_module module) const -> Row_sum {
    return fold(Steps<field_rows_limit>(row.count), Row_sum{}, [&](const uint index, const Row_sum held) {
        const uint times = metal::max(row.first[index].count, 1U);
        const float span = spanned(float3(row.first[index].span), row.first[index].size, module);
        const bool wider = span > held.widest;
        return Row_sum{held.length + float(times) * span, held.count + times, wider ? span : held.widest, wider ? index : held.entry};
    });
}

inline auto material_bond::met(const material_division_unit_rows row, const float offset, const Bond_module module, const float spread, const uint order) const -> Row_unit {
    const auto passed = [&](const uint index, const Row_unit held) {
        const uint entry = order != 0U ? shuffled_entry(index, row.count, order) : index;
        const float span = spanned(float3(row.first[entry].span), row.first[entry].size, module) + spread;
        return Row_unit{entry, metal::max(row.first[entry].count, 1U), held.place + int(held.times), held.end(), span};
    };
    const Row_unit held = fold(Steps<field_rows_limit>(row.count), Row_unit{}, passed, [&](const Row_unit held) { return held.times == 0U || offset >= held.end(); });
    const uint copy = metal::min(Steps<material_bond_count>(safe_div(offset - held.start, held.span)).count, metal::max(held.times, 1U) - 1U);
    return held.moved(float(copy) * held.span, int(copy));
}

// --- [DRAWINGS]

inline auto material_bond_drawing::letter(const int2 place) const -> uint {
    const int2 size = extent();
    const int2 held = Repeating_lattice::homeward<int>(place, int2(size.x, 0), int2(int(step), size.y));
    const uint entry = uint((size.y - 1 - held.y) * size.x + held.x);
    return entry < marks.count ? marks.first[entry].letter : 0U;
}

// --- [BONDS]

inline auto material_bond::repeated(const Bond_module module, const float most, const int lane) const -> float2 {
    const auto joined = [&](const float2 held, const float next) {
        const float shared = shortest_shared(held.x, next);
        return shared <= most ? float2(shared, held.y) : float2(metal::max(held.x, next), 0.0F);
    };
    const auto drawn = [&](const uint entry, const float2 held) {
        const material_bond_drawing drawing = drawings.first[entry - 1U];
        const int2 places = drawing.extent();
        const float lifts = drawing.step != 0U ? float(places.x) / float(shared_step(uint2(uint(places.x), drawing.step))) : 1.0F;
        return joined(held, squared(drawing, module)[lane] * (lane == 0 ? float(places.x) : float(places.y) * lifts));
    };
    const auto divided = [&](const uint index, const float2 held) {
        const material_division row = divisions.first[index];
        const auto rowed = [&] {
            const Row_sum units = summed(row.units, module);
            const float pace = units.laid(module.jointed(row.joint).width - module.joint);
            const auto advanced = [&](const uint entry, const float2 found) {
                const uint inside = row.units.first[entry].inside;
                const material_division next = inside - 1U < divisions.count ? divisions.first[inside - 1U] : material_division{};
                const float turns = metal::abs(float(units.count) * safe_div(metal::dot(float3(next.advance), module.pitch), summed(next.units, module).length));
                return turns > 0x1p-12F ? joined(found, pace * shortest_shared(1.0F, turns) / turns) : found;
            };
            return units.length > 0.0F ? fold(Steps<field_rows_limit>(row.units.count), joined(held, pace), advanced) : held;
        };
        return row.drawing - 1U < drawings.count ? drawn(row.drawing, held) : row.lane() == lane ? rowed() : held;
    };
    const float2 found = fold(Steps<field_rows_limit>(most > 0.0F ? divisions.count : 0U), float2(0.0F, 1.0F), divided);
    return found.x > 0.0F && diaper - 1U < drawings.count ? drawn(diaper, found) : found;
}

inline auto material_bond::repeats(const float3 size, const material_joint_width_rows joints, const float2 most) const -> float2 {
    const Bond_module stated = Bond_module::stated(size, joints, 0.0F);
    const float2 along = repeated(stated, most.x, 0);
    const float2 up = repeated(stated, most.y, 1);
    return float2(along.x * along.y, up.x * up.y);
}

inline auto material_bond::module(const float3 size, const material_joint_width_rows joints, const Pattern_period period) const -> Bond_module {
    const Bond_module stated = Bond_module::stated(size, joints, period.length);
    const float2 lengths(repeated(stated, 1.5F * period.length.x, 0).x, repeated(stated, 1.5F * period.length.y, 1).x);
    return with<&Bond_module::closed>(stated, Lattice_repeat::fitted(period, lengths).count * lengths);
}

inline auto material_bond::smallest(const Bond_module module, const Unit_box wall) const -> float3 {
    struct Narrowest {
        float3 least;
        uint3 inner;
    };

    constexpr uint known = 32U;
    const bool3 ended = metal::isfinite(float3(wall.low)) || metal::isfinite(float3(wall.high));
    const auto squeezed = [&](const int lane, const float pace) {
        const bool closes = lane < 2 && pace > 0.0F && module.closed[metal::min(lane, 1)] > 0.0F;
        return closes ? metal::min(1.0F, module.period[lane] / (metal::max(metal::rint(module.closed[lane] / pace), 1.0F) * pace)) : 1.0F;
    };
    const auto narrowed = [&](const uint index, const Narrowest held) {
        const material_division row = divisions.first[index];
        const bool draws = row.drawing - 1U < drawings.count;
        const bool3 own = draws ? bool3(true, true, false) : int3(0, 1, 2) == row.lane();
        const uint3 inner = index < known ? (held.inner >> index) & 1U : uint3(1U);
        const auto entered = [&](const uint3 parts, const uint inside) { return inside - 1U < known ? parts | ((inner | uint3(own)) << (inside - 1U)) : parts; };
        const auto drawn = [&] {
            const material_bond_drawing drawing = drawings.first[row.drawing - 1U];
            const float2 places = squared(drawing, module);
            const float2 narrower(module.jointed(drawing.perpend).least - module.jointed(drawing.perpend).width, module.jointed(drawing.bed).least - module.jointed(drawing.bed).width);
            const float2 least = (places + narrower) * float2(squeezed(0, places.x), squeezed(1, places.y));
            const auto lettered = [&](const uint entry, const uint3 parts) { return entered(parts, drawing.letters.first[entry].inside); };
            return Narrowest{metal::min(held.least, float3(least, INFINITY)), fold(Steps<field_rows_limit>(drawing.letters.count), held.inner, lettered)};
        };
        const auto rowed = [&] {
            const bool cut = metal::any(own && (ended || inner != 0U));
            const float shortest = metal::dot(float3(row.least), module.pitch);
            const float narrower = module.jointed(row.joint).least - module.joint;
            const float squeeze = squeezed(row.lane(), summed(row.units, module).laid(module.jointed(row.joint).width - module.joint));
            const auto least = [&](const material_division_unit_rows units, const Narrowest start) {
                return fold(Steps<field_rows_limit>(units.count), start, [&](const uint entry, const Narrowest found) {
                    const float span = spanned(float3(units.first[entry].span), units.first[entry].size, module);
                    const float shown = cut ? metal::min(span, shortest > 0.0F ? shortest : 0.25F * span) : span;
                    return Narrowest{metal::select(found.least, metal::min(found.least, (shown + narrower) * squeeze), own && span > 0.0F), entered(found.inner, units.first[entry].inside)};
                });
            };
            const Narrowest ends =
                fold(Steps<field_rows_limit>(cut ? row.endings.count : 0U), held, [&](const uint entry, const Narrowest found) { return least(row.endings.first[entry].units, found); });
            return least(row.units, cut ? least(row.last, least(row.first, ends)) : ends);
        };
        return draws ? drawn() : rowed();
    };
    return fold(Steps<field_rows_limit>(divisions.count), Narrowest{float3(INFINITY), uint3(0U)}, narrowed).least;
}

[[gnu::always_inline]] inline auto material_bond::at(const float3 point, const Unit_box wall, const Bond_module module, const Bond_corners corners) const -> Unit_place {
    struct Walk {
        Unit_place held;
        uint division;
        int course;
        uint parted;
    };

    const auto entered = [](const Walk walk, const int lane, const float2 whole, const float2 limits, const uint joint, const int place) {
        Walk next = walk;
        const float2 piece(metal::max(whole.x, limits.x), metal::min(whole.y, limits.y));
        const int outer = walk.held.address[lane];
        next.held.low_joints[lane] = piece.x > walk.held.piece.low[lane] ? joint : walk.held.low_joints[lane];
        next.held.high_joints[lane] = piece.y < walk.held.piece.high[lane] ? joint : walk.held.high_joints[lane];
        next.held.whole.low[lane] = whole.x;
        next.held.whole.high[lane] = whole.y;
        next.held.piece.low[lane] = piece.x;
        next.held.piece.high[lane] = piece.y;
        next.held.address[lane] = ((walk.parted >> uint(lane)) & 1U) != 0U ? (outer + int(outer >= 0)) * int(material_bond_count) + place : place;
        next.held.key = mixed_word(walk.held.key + as_type<uint>(place));
        next.parted = walk.parted | (1U << uint(lane));
        next.course = place;
        return next;
    };

    const auto filled = [](const Walk walk, const uint kind, const uint quarters, const uint inside) {
        Walk next = walk;
        next.held.kind = kind != 0U ? kind : walk.held.kind;
        next.held.quarters = quarters;
        next.division = inside;
        return next;
    };

    const auto rowed = [&](const Walk walk, const material_division row) __attribute__((always_inline)) {
        const int lane = row.lane();
        const float low = walk.held.piece.low[lane];
        const float high = walk.held.piece.high[lane];
        const float x = metal::clamp(point[lane], low, high);
        const bool2 ends(metal::isfinite(low), metal::isfinite(high));
        const bool both = metal::all(ends);
        const bool mirrors = row.cut == material_row_cut_middle;
        const bool back = ends.y && (!ends.x || row.cut == material_row_cut_first);
        const float halves = both && mirrors ? 2.0F : 1.0F;
        const material_joint_width joint = module.jointed(row.joint);
        const float stated = joint.width - module.joint;
        const float2 give(metal::min(joint.least - joint.width, 0.0F) - bond_slack, metal::max(joint.most - joint.width, 0.0F) + bond_slack);
        const float least = metal::dot(float3(row.least), module.pitch);
        const bool outer = lane == 0 && (walk.parted & 1U) == 0U;
        const auto named = [&](const Bond_corner corner) { return outer && corner.ending != 0U ? row_named<&material_row_ending::name>(row.endings, corner.ending) : row.endings.count; };
        const uint2 endings(named(corners.low), named(corners.high));
        const bool folded = mirrors || endings.y < row.endings.count;
        const auto ending = [&](const material_division_unit_rows units, const Bond_corner corner, const bool inward) -> Row_end {
            const Row_sum square = summed(units, module);
            const auto cornered = [&]() -> Row_end {
                const material_division_unit shared = units.first[0];
                const float own = spanned(float3(shared.span), shared.size, module);
                const bool given = metal::dot(float3(shared.around), module.pitch) > own;
                const float flare = given ? corner.flare * shared.span[2] * module.pitch.z : 0.0F;
                const float beside = units.count > 1U ? spanned(float3(units.first[1].span), units.first[1].size, module) : 0.0F;
                return {units, flare > 0.0F && beside <= 2.0F * flare ? Row_sum{own + flare, 1U, own, 0U} : square, own, flare, given};
            };
            return outer && inward && corner.turns != 0U && units.count > 0U ? cornered() : Row_end{units, square};
        };
        const Row_sum again = summed(row.units, module);
        const Row_end near = ends.x ? ending(endings.x < row.endings.count ? row.endings.first[endings.x].units : row.first, corners.low, true) : Row_end{};
        const Row_end far = ends.y ? ending(endings.y < row.endings.count ? row.endings.first[endings.y].units : mirrors ? row.first : row.last, corners.high, folded) : Row_end{};
        const Row_sum quoin = near.sum;
        const Row_sum closing = far.sum;
        const float between = high - low + joint.width - quoin.laid(stated) - closing.laid(stated);
        const float closers = metal::max(float(quoin.count + closing.count) - 1.0F, 1.0F);
        const bool quoined = !both || between >= least || (between >= closers * give.x && between <= closers * give.y);
        const Row_sum begun = quoined ? quoin : Row_sum{};
        const Row_sum ended = quoined ? closing : Row_sum{};
        const int once = int(begun.count + ended.count);
        const float pace = again.laid(stated);
        const auto fraction = [](const float turns) { return metal::abs(turns - metal::rint(turns)) < 0x1p-12F ? 0.0F : metal::fract(turns); };
        const auto shift = [&] {
            const float3 strayed = float3(row.stray) * (2.0F * unit_draws(cell_words(walk.held.key)).x - 1.0F);
            const auto passed = [&](const uint index, const float2 held) {
                const float times = metal::min(float(metal::max(row.units.first[index].count, 1U)), held.y);
                return float2(held.x + times * spanned(float3(row.units.first[index].span), row.units.first[index].size, module), held.y - times);
            };
            const uint courses = lane == 1 && (walk.parted & 2U) == 0U ? uint(wrapped_index(corners.course, int(again.count))) : 0U;
            const float moved = fold(Steps<field_rows_limit>(row.units.count), float2(0.0F, float(courses)), passed, [](const float2 held) { return held.y > 0.0F; }).x;
            return fraction(safe_div(metal::dot(float3(row.shift) + float3(row.advance) * float(walk.course) + strayed, module.pitch) - moved, again.length));
        };
        const float share = (back ? ended.count : begun.count) > 0U ? 0.0F : shift();

        const auto searched = [&](const float offset, const float spread, const int turns) {
            const float laid = again.laid(spread);
            const int turn = int(metal::floor(offset / laid));
            const int wrapped = wrapped_index(turn, turns);
            const uint order = row.shuffled != 0U ? mixed_word(walk.held.key + 1U + as_type<uint>(wrapped)) | 1U : 0U;
            return met(row.units, metal::max(offset - float(turn) * laid, 0.0F), module, spread, order).moved(float(turn) * laid, wrapped * int(again.count));
        };

        const auto bounded = [&]() -> Row_setting {
            const auto room = [&](const float spread) { return high - low + module.joint + spread - begun.laid(spread) - ended.laid(spread); };
            const auto narrowest = [&](const float span) { return least > 0.0F ? least : 0.25F * span; };
            const float whole = room(stated);
            const Row_unit opening = share > 0.0F ? searched(-share * pace, stated, 0) : Row_unit{};
            const float shown = opening.start + opening.span + share * pace;
            const bool sliver = shown < narrowest(opening.span) - bond_slack;
            const float ahead = sliver ? share * pace - shown : share * pace;
            const bool leads = share > 0.0F && ahead > 0.0F && halves * ahead + narrowest(pace / float(again.count)) <= whole + bond_slack;
            const float lead = leads ? ahead : 0.0F;
            const int led = leads ? -opening.place - int(sliver) : 0;

            const float side = whole / halves - lead;
            const Row_unit crossing = searched(metal::max(side, 0.0F), stated, 0);
            const float rest = halves * (side - crossing.start);
            const bool centered = row.cut == material_row_cut_ends;
            const bool even = centered || (halves == 1.0F && leads);
            const float times = metal::rint(whole / pace);
            const float taken = metal::rint(rest / crossing.span);
            const int count = once + (even ? int(times) * int(again.count) + int(leads) : int(halves) * (crossing.place + led) + int(taken));
            const float growth = (even ? whole - times * pace : rest - taken * crossing.span) / float(metal::max(count - 1, 1));
            const bool fits = count > 0 && !(even && row.shuffled != 0U) && growth >= give.x && growth <= give.y;
            const float grown = fits ? growth : 0.0F;
            const float spread = stated + grown;
            const float opened = lead + grown * float(led);
            const float gap = joint.width + grown;

            const auto parted = [&]() -> Row_setting {
                const float left = room(spread) / halves - opened;
                const Row_unit natural{crossing.entry, crossing.times, crossing.place, crossing.start + float(crossing.place) * grown, crossing.span + grown};
                const float open = halves * (left - natural.start);
                const float shortest = narrowest(natural.span);
                const bool resumes = fits && !even;
                const Row_unit cut = !resumes && open > bond_slack && open < shortest - bond_slack ? searched(metal::max(left - shortest / halves, 0.0F), spread, 0) : natural;
                const float length = metal::max(halves * (left - cut.start), 0.0F);
                const float widest = again.widest + spread;
                const int pieces = resumes ? int(taken) : int(metal::ceil(length / widest - 0x1p-10F));
                const bool longer = pieces > 0 && length > float(pieces) * (cut.span + bond_slack);
                return {spread, gap, opened, led, 1.0F, 0, longer ? Row_unit{again.entry, cut.times, cut.place, cut.start, widest} : cut, length, pieces};
            };
            const auto balanced = [&]() -> Row_setting {
                const float turned = fits ? opened : pace * fraction(share + 0.5F * (fraction(whole / pace) + 1.0F));
                return {spread, gap, turned, turned > 0.0F ? int(again.count) : 0};
            };
            return centered ? balanced() : parted();
        };

        const auto closed = [&]() -> Row_setting {
            const float turns = metal::max(metal::rint(module.closed[lane] / pace), 1.0F);
            const float grown = metal::clamp((module.period[lane] / turns - pace) / float(again.count), metal::min(joint.least - joint.width, 0.0F), metal::max(joint.most - joint.width, 0.0F));
            const float laid = pace + float(again.count) * grown;
            return {stated + grown, joint.width + grown, share * laid, int(again.count), module.period[lane] / (turns * laid), int(turns)};
        };

        const bool endless = again.length <= 0.0F;
        const auto stood = [&]() -> Row_setting { return {stated, joint.width, share * pace, int(again.count)}; };
        const Row_setting set = endless ? Row_setting{stated, joint.width} : both ? bounded() : !metal::any(ends) && lane < 2 && module.closed[metal::min(lane, 1)] > 0.0F ? closed() : stood();

        const float half = 0.5F * set.gap;
        const float opening = begun.laid(set.spread);
        const float closure = ended.laid(set.spread);
        const bool early = ends.x && x - low + half < opening;
        const bool late = !early && ends.y && high - x + half < closure;
        const bool repeated = !early && !late;
        const float from = (ends.x ? low + opening : 0.0F) + set.lead * set.scale;
        const float till = high - closure - set.lead;
        const float reached = (back ? till - x : x - from) + half;
        const bool past = set.length >= 0.0F && reached >= set.cut.start;
        const bool cuts = repeated && past && set.pieces > 0 && reached < set.cut.start + set.length;
        const bool mirrored = late ? folded : repeated && (back || (halves > 1.0F && past && !cuts));
        const float base = early ? low : late ? (folded ? high : high + set.gap - closure) : mirrored ? till : from;
        const float offset = metal::max(((mirrored ? base - x : x - base) + half) / set.scale, repeated ? -INFINITY : 0.0F);
        const float share_cut = set.length / float(metal::max(set.pieces, 1));
        const auto cut = [&] {
            const int piece = metal::min(int((reached - set.cut.start) / share_cut), set.pieces - 1);
            return set.cut.moved(float(piece) * share_cut, piece);
        };
        const Row_end end = late ? far : near;
        const float edge = end.own + set.spread + end.flare;
        const bool shares = !repeated && end.given && offset < edge;
        const auto opening_unit = [&] {
            const Row_unit laid = met(end.units, shares ? 0.0F : metal::max(offset, end.given ? end.own + set.spread : 0.0F), module, set.spread, 0U);
            const float joints = set.gap * (late ? corners.high.flare : corners.low.flare);
            return shares ? Row_unit{laid.entry, laid.times, laid.place, 0.0F, end.flare > 0.0F ? edge - joints : edge} : laid;
        };
        const Row_unit unit = cuts ? cut() : !repeated ? opening_unit() : endless ? Row_unit{} : searched(offset, set.spread, set.turns);
        const int before = early || (late && folded) ? 0 : late ? -int(ended.count) : int(mirrored ? ended.count : begun.count) + set.led;
        const int place = unit.place + before;
        const bool beside = !repeated && !shares && end.flare > 0.0F;
        const float2 limits = repeated ? float2(ends.x ? low + opening : low, ends.y ? high - closure : high)
                                       : float2(beside && !mirrored ? metal::max(low, base + edge) : low, beside && mirrored ? metal::min(high, base - edge) : high);
        const auto edges = [&](const float span) {
            const float2 reach(unit.start * set.scale, (unit.start + span) * set.scale - set.gap);
            return repeated && endless ? limits : mirrored ? base - reach.yx : base + reach;
        };
        const float2 taken = edges(cuts ? share_cut : unit.span);
        const material_division_unit_rows rows = repeated ? row.units : end.units;
        const material_division_unit laid = unit.entry < rows.count ? rows.first[unit.entry] : material_division_unit{};
        Walk next = entered(walk, lane, edges(unit.span), float2(metal::max(taken.x, limits.x), metal::min(taken.y, limits.y)), row.joint, mirrored ? -1 - place : place);
        next.course += lane == 1 && (walk.parted & 2U) == 0U ? corners.course : 0;
        next.held.size = laid.size != 0U ? laid.size : walk.held.size;
        next.held.turned = shares ? 1U + uint(late) : walk.held.turned;
        return filled(next, laid.kind, laid.quarters, laid.inside);
    };

    struct Grid {
        int place;
        float pitch;
        float gap;
        float base;
        int places;
        int turns;
    };

    const auto drawn = [&](const Walk walk, const material_division row, const material_bond_drawing drawing) __attribute__((always_inline)) {
        const int2 extent = drawing.extent();
        const bool rigid = fold(Steps<field_rows_limit>(drawing.letters.count), false, [&](const uint index, const bool held) {
            const material_bond_letter letter = drawing.letters.first[index];
            return held || (letter.joined != material_joining_none && letter.inside == 0U);
        });
        const float2 places = squared(drawing, module);
        const auto gridded = [&](const int lane, const uint entry) -> Grid {
            const float low = walk.held.piece.low[lane];
            const float high = walk.held.piece.high[lane];
            const bool2 ends(metal::isfinite(low), metal::isfinite(high));
            const material_joint_width joint = module.jointed(entry);
            const float2 give = float2(metal::min(joint.least - joint.width, 0.0F), metal::max(joint.most - joint.width, 0.0F)) * float(!rigid);
            const float stated = places[lane];
            const auto placed = [&](const float base, const float pitch, const float gap, const int places, const int turns) -> Grid {
                return {int(metal::floor((metal::clamp(point[lane], low, high) - base + 0.5F * gap) / pitch)), pitch, gap, base, places, turns};
            };
            const auto bounded = [&] {
                const float room = high - low + joint.width;
                const float count = metal::max(metal::rint(room / stated), 1.0F);
                const float growth = (room - count * stated) / metal::max(count - 1.0F, 1.0F);
                const float spare = room - metal::floor(room / stated) * stated;
                const float base = low + spare * row.margin();
                const bool fits = growth >= give.x - bond_slack && growth <= give.y + bond_slack;
                return fits ? placed(low, stated + growth, joint.width + growth, int(count), 0) : placed(base, stated, joint.width, 0, 0);
            };
            const auto closed = [&] {
                const float turns = metal::max(metal::rint(module.closed[lane] / stated), 1.0F);
                const float pitch = module.period[lane] / turns;
                return placed(0.0F, pitch, joint.width + metal::clamp(pitch - stated, give.x, give.y), 0, int(turns));
            };
            const auto open = [&] { return placed(ends.x ? low : ends.y ? high + joint.width : 0.0F, stated, joint.width, 0, 0); };
            return metal::all(ends) ? bounded() : !metal::any(ends) && module.closed[lane] > 0.0F ? closed() : open();
        };
        const Grid grids[2] = {gridded(0, drawing.perpend), gridded(1, drawing.bed)};
        const int2 place(grids[0].place, grids[1].place);
        const uint own = drawing.letter(place);
        const material_bond_letter letter = own - 1U < drawing.letters.count ? drawing.letters.first[own - 1U] : material_bond_letter{};
        const int2 whole(extent.x, extent.y * (drawing.step != 0U ? extent.x : 1));
        const auto parted = [&](const Walk held, const int lane, const uint joint) {
            const Grid grid = grids[lane];
            const int2 side(int(lane == 0), int(lane == 1));
            const auto joined = [&](const int way) {
                const auto next = [&](const int passed) { return place + side * way * (passed + 1); };
                const auto same = [&](const int passed) { return (grid.places == 0 || (next(passed)[lane] >= 0 && next(passed)[lane] < grid.places)) && drawing.letter(next(passed)) == own; };
                const bool joins = ((uint(letter.joined) >> uint(lane)) & 1U) != 0U;
                return fold(Steps<field_rows_limit>(joins ? uint(grid.places > 0 ? grid.places : whole[lane]) - 1U : 0U), 0, [](const uint, const int passed) { return passed + 1; }, same);
            };
            const int before = joined(-1);
            const int after = joined(1);
            const bool endless = grid.places == 0 && whole[lane] > 1 && before + after + 1 >= whole[lane];
            const float2 limits(held.held.piece.low[lane], held.held.piece.high[lane]);
            const float2 edges(grid.base + float(place[lane] - before) * grid.pitch, grid.base + float(place[lane] + after + 1) * grid.pitch - grid.gap);
            return entered(held, lane, endless ? limits : edges, limits, joint, endless ? 0 : wrapped_index(place[lane] - before, grid.turns));
        };
        return filled(parted(parted(walk, 0, drawing.perpend), 1, drawing.bed), letter.kind, letter.quarters, letter.inside);
    };

    const auto divided = [&](const uint, const Walk walk) {
        const material_division row = divisions.first[walk.division - 1U];
        return row.drawing - 1U < drawings.count ? drawn(walk, row, drawings.first[row.drawing - 1U]) : rowed(walk, row);
    };
    const Walk start{{wall, wall, {0, 0, 0}, cell_root(0U)}, 1U, 0, 0U};
    const Unit_place found = fold(Steps<material_bond_depth>(), start, divided, [&](const Walk walk) { return walk.division - 1U < divisions.count; }).held;

    const auto patterned = [&] {
        const material_bond_drawing drawing = drawings.first[diaper - 1U];
        const float2 widths(module.jointed(drawing.perpend).width, module.jointed(drawing.bed).width);
        const float2 pitch = squared(drawing, module) * metal::select(float2(1.0F), safe_div(module.period, module.closed), module.closed > 0.0F);
        const float2 middle = 0.5F * (float3(found.whole.low).xy + float3(found.whole.high).xy);
        const uint own = drawing.letter(int2(metal::floor((middle + 0.5F * widths) / pitch)));
        const material_bond_letter letter = own - 1U < drawing.letters.count ? drawing.letters.first[own - 1U] : material_bond_letter{};
        return with<&Unit_place::kind>(found, letter.kind != 0U && (letter.instead == 0U || letter.instead == found.kind) ? letter.kind : found.kind);
    };
    const bool bounded = metal::all(metal::isfinite(float3(found.whole.low).xy + float3(found.whole.high).xy));
    return bounded && diaper - 1U < drawings.count ? patterned() : found;
}

#endif
