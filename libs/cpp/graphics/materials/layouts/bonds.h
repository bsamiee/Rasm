#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_bond_depth = 6, material_bond_windings = 64 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) material_axis : uint32_t {
    material_axis_up MEANING("Courses, one above another"),
    material_axis_along MEANING("Units of a course"),
    material_axis_through MEANING("Leaves of the wall, from its face inward")
} material_axis;

typedef enum __attribute__((enum_extensibility(closed))) material_laying : uint32_t {
    material_laying_repeated MEANING("Again and again along the row"),
    material_laying_first MEANING("Once, where the row begins"),
    material_laying_last MEANING("Once, where the row ends")
} material_laying;

typedef struct material_division_unit {
    packed_float2 span PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Lengths and heights of a unit it takes along the axis");
    uint32_t count PARAMETER(parameter_unit_one, 0, 4096, "Times it is laid in a row, 0 for once");
    uint32_t kind ENTRY("kinds", "Kind of unit it is, as stretcher, header or closer");
    uint32_t inside ENTRY("divisions", "Division its inside follows, none for one whole unit");
    material_laying laid;
    uint32_t quarters PARAMETER(parameter_unit_one, 0, 3, "Quarter turns of the piece in its place");
} material_division_unit;

MATERIAL_ROWS(material_division_unit);

typedef struct material_division {
    material_division_unit_rows units MEANING("Units in the order they are laid");
    material_axis axis;
    packed_float2 shift PARAMETER(parameter_unit_one, -64.0F, 64.0F, "Lengths and heights the row starts at, where nothing is laid first");
    packed_float2 advance PARAMETER(parameter_unit_one, -64.0F, 64.0F, "Further shift with each course or place of the division around it");
    uint32_t joint ENTRY("joints", "Joint between its units, as bed or perpend");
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

    auto measured(const float2 pitch) const -> struct Row_measure;
    auto entry(const float offset, const material_laying set, const float2 pitch) const -> struct Row_entry;
#endif
} material_division;

MATERIAL_ROWS(material_division);

typedef struct material_unit_kind {
    float projection PARAMETER(parameter_unit_meter, -0.5F, 0.5F, "Distance its face stands proud of the wall line, set back below 0") USUAL(-0.02F, 0.03F);
} material_unit_kind;

MATERIAL_ROWS(material_unit_kind);

typedef struct material_joint_width {
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Width of the gap between two units") USUAL(0.0F, 0.02F);
    float least PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Narrowest it may become where a row has to end on a line");
    float most PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Widest it may become there");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth of the gap where nothing fills it") USUAL(0.002F, 0.05F);
} material_joint_width;

MATERIAL_ROWS(material_joint_width);

typedef struct material_bond {
    material_unit_kind_rows kinds MEANING("Kinds of unit the divisions name");
    material_joint_width_rows joints MEANING("Joints the divisions name");
    material_division_rows divisions MEANING("The first divides the whole wall, and units name the ones inside them. None leaves one undivided piece");
#ifdef __METAL_VERSION__
    auto windings(const float2 pitch) const -> uint;
    auto at(const float3 point, const struct Unit_box wall, const float2 pitch, const float2 period) const -> struct Unit_place;
#endif
} material_bond;

#ifdef __METAL_VERSION__

struct Row_measure {
    float3 spans = 0.0F;
    uint3 counts = 0U;
};

struct Row_entry {
    uint entry = 0U;
    uint place = 0U;
    float start = 0.0F;
    float span = 0.0F;
    uint passed = 0U;
    float reached = 0.0F;
    bool found = false;
};

struct Unit_box {
    float3 low = -INFINITY;
    float3 high = INFINITY;
};

struct Unit_place {
    Unit_box box;
    uint key;
    int3 address = 0;
    uint kind = 0U;
    uint quarters = 0U;
    uint3 joints = 0U;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

inline auto material_division::measured(const float2 pitch) const -> Row_measure {
    return fold(Steps<material_rows_limit>(units.count), Row_measure{}, [&](const uint index, const Row_measure held) {
        const material_division_unit unit = units.first[index];
        const uint3 own = uint3(uint3(0U, 1U, 2U) == uint(unit.laid)) * metal::max(unit.count, 1U);
        return Row_measure{held.spans + float3(own) * metal::dot(float2(unit.span), pitch), held.counts + own};
    });
}

inline auto material_division::entry(const float offset, const material_laying set, const float2 pitch) const -> Row_entry {
    const auto passed = [&](const uint index, const Row_entry held) {
        const material_division_unit unit = units.first[index];
        const float span = metal::dot(float2(unit.span), pitch);
        const uint times = metal::max(unit.count, 1U);
        const uint copy = Steps<4096U>(metal::floor(safe_div(offset - held.reached, span))).count;
        const uint place = metal::min(copy, times - 1U);
        const float end = held.reached + float(times) * span;
        return unit.laid == set ? Row_entry{index, held.passed + place, held.reached + float(place) * span, span, held.passed + times, end, offset < end} : held;
    };
    return fold(Steps<material_rows_limit>(units.count), Row_entry{}, passed, [](const Row_entry held) { return !held.found; });
}

// --- [BONDS]

inline auto material_bond::windings(const float2 pitch) const -> uint {
    const uint courses = divisions.first[0].measured(pitch).counts.x;
    const auto closes = [&](const uint repeats) {
        return fold(Steps<material_rows_limit>(divisions.count), true, [&](const uint index, const bool held) {
            const material_division row = divisions.first[index];
            const float turns = float(repeats * courses) * safe_div(metal::dot(float2(row.advance), pitch), row.measured(pitch).spans.x);
            return held && metal::abs(turns - metal::rint(turns)) <= 4.0F * FLT_EPSILON * metal::max(1.0F, metal::abs(turns));
        });
    };
    return fold(Steps<material_bond_windings>(), 1U, [](const uint, const uint held) { return held + 1U; }, [&](const uint held) { return !closes(held); });
}

inline auto material_bond::at(const float3 point, const Unit_box wall, const float2 pitch, const float2 period) const -> Unit_place {
    struct Walk {
        Unit_place held;
        uint division;
        int course;
        bool whole;
    };

    const auto divided = [&](const uint division) { return division > 0U && division <= divisions.count && divisions.first[division - 1U].units.count > 0U; };
    const auto entered = [&](const uint level, const Walk walk) {
        const material_division row = divisions.first[walk.division - 1U];
        const int lane = row.lane();
        const float low = walk.held.box.low[lane];
        const float high = walk.held.box.high[lane];
        const Row_measure measure = row.measured(pitch);
        const bool begins = metal::isfinite(low);
        const float opened = begins ? low + measure.spans.y : low;
        const float closed = metal::isfinite(high) ? high - measure.spans.z : high;
        const auto once = [&](const float from, const material_laying set) {
            const Row_entry found = row.entry(point[lane] - from, set, pitch);
            return Row_entry{found.entry, found.place, from + found.start, found.span};
        };
        const float length = lane < 2 && !begins ? period[lane] : 0.0F;
        const uint winding = lane == 1 && length > 0.0F ? windings(pitch) : 1U;
        const Lattice_repeat fitted = Lattice_repeat::fitted(float2(length, 0.0F), float2(measure.spans.x, 0.0F), float2(float(winding), 1.0F));
        const float pace = fitted.pitch.x;
        const float stretch = safe_div(pace, measure.spans.x, 1.0F);
        const float shifted = metal::dot(float2(row.shift) + float2(row.advance) * float(walk.course), pitch) * stretch;
        const float from = begins ? opened + (measure.counts.y > 0U ? 0.0F : shifted) : shifted;
        const float repeat = metal::floor(safe_div(point[lane] - from, pace));
        const Row_entry again = row.entry((point[lane] - from - repeat * pace) / stretch, material_laying_repeated, pitch);
        const bool first = begins && measure.counts.y > 0U && point[lane] < opened;
        const bool last = metal::isfinite(high) && measure.counts.z > 0U && point[lane] >= closed;
        const Row_entry found = first  ? once(low, material_laying_first)
                                : last ? once(closed, material_laying_last)
                                       : Row_entry{again.entry, again.place, from + repeat * pace + again.start * stretch, again.span * stretch};
        const int place = int(found.place) + (first ? 0 : last ? -int(measure.counts.z) : int(begins) * int(measure.counts.y) + int(fitted.wrapped(float2(repeat, 0.0F)).x) * int(measure.counts.x));
        const uint set = first ? 1U : last ? 2U : 0U;
        const material_division_unit unit = row.units.first[found.entry];
        const float least = first || last ? low : opened;
        const float most = first || last ? high : closed;
        Unit_place next = walk.held;
        next.box.low[lane] = metal::max(found.start, least);
        next.box.high[lane] = metal::min(found.start + found.span, most);
        next.key = mixed_word(mixed_word(mixed_word(next.key + level) + set) + as_type<uint>(place));
        next.address[lane] = place;
        next.kind = unit.kind;
        next.quarters = unit.quarters;
        next.joints[lane] = row.joint;
        return Walk{next, unit.inside, place, !divided(unit.inside)};
    };
    const Walk start{{wall, cell_root(0U)}, 1U, 0, !divided(1U)};
    return fold(Steps<material_bond_depth>(), start, entered, [](const Walk walk) { return !walk.whole; }).held;
}

#endif
