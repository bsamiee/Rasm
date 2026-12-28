#pragma once

#include "bonds.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/chipping.h"
#include "graphics/shading/primitives.h"
#include "unit_list.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/loss.h"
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

// --- [VALUES] --------------------------------------------------------------------------

enum { material_cell_corners = 32, material_cell_units = 16, material_unit_divisions = 32, material_ashlar_divisions = 4, material_unit_window = 16, material_arch_units = 1023 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_tessellation : uint32_t { material_tessellation_cell, material_tessellation_ashlar, material_tessellation_fan } material_tessellation;

typedef struct SUBJECT(pattern) material_cell_corner {
    packed_float4 reach PARAMETER(parameter_unit_one, -32.0F, 32.0F, "Place of the corner: lengths and heights of a unit across, then lengths and heights up");
    float bulge PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Bulge of the side that leaves it: tangent of a quarter of its arc, 0 straight");
} material_cell_corner;

typedef struct SUBJECT(pattern) material_cell_part {
    uint32_t sides PARAMETER(parameter_unit_one, 0, material_cell_corners, "Corners the unit takes in turn, 2 spanning a rectangle and 0 for no unit");
    packed_float2 pitch PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Lengths and heights across after which the unit repeats by itself, as in courses of their own width, 0 to repeat with the cell");
    uint32_t kind WORD("Name of its kind, as header or dot, for stages that treat some pieces differently");
    float rise PARAMETER(parameter_unit_meter, -0.25F, 0.25F, "Face height above the course for a projecting or recessed unit");
} material_cell_part;

typedef struct SUBJECT(pattern) material_cell {
    material_cell_corner corners MEANING("Corners of each unit in turn, from x toward y")[material_cell_corners];
    material_cell_part parts MEANING("Units of the cell")[material_cell_units];
    packed_float4 along PARAMETER(parameter_unit_one, -32.0F, 32.0F, "First step after which the cell repeats, in the terms of the corners");
    packed_float4 up PARAMETER(parameter_unit_one, -32.0F, 32.0F, "Second step after which the cell repeats");
    float ratio PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Heights a length must span for the pattern to close, joints widening around other units, 0 for any");
} material_cell;

typedef struct SUBJECT(variation) material_tolerance {
    simd_float2 shift PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of a unit's place") USUAL(0.0F, 0.003F);
    simd_float2 size PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of a unit's length and height") USUAL(0.0F, 0.004F);
    simd_float2 tilt PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Standard deviation of the slope of a unit's face") USUAL(0.0F, 0.04F);
    float turn PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Standard deviation of a unit's turn in the plane") USUAL(0.0F, 0.03F);
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of how far a unit stands proud") USUAL(0.0F, 0.005F);
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Standard deviation of an outline from its straight line") USUAL(0.0F, 0.002F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Longest distance between departures of an outline") USUAL(0.01F, 0.1F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Departure each halving of that distance keeps") USUAL(0.3F, 0.7F);
    float drift PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Standard deviation of a whole course from its line") USUAL(0.0F, 0.01F);
    float span PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between departures of a course, 0 for straight ones") USUAL(0.5F, 3.0F);
#ifdef __METAL_VERSION__
    auto posed(const uint4 words, const float2 slack) const -> struct Unit_pose;
#endif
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
    auto raised(const Surface_location within, const float2 half_extent) const -> Dual<2>;
#endif
} material_crown;

typedef struct SUBJECT(pattern) material_arch {
    simd_float2 spring PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Midpoint of the springing line, to the right of the first unit and above it");
    float span PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Clear width between springings, 0 for no arch");
    float rise PARAMETER(parameter_unit_meter, 0.0F, 50.0F, "Rise of the intrados above the springing line, up to half the span");
    float ring PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Radial thickness of the ring, one unit length with its joint at 0");
    float jamb PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Height of the opening below the springing line, 0 for an arch inlaid in its wall");
    uint32_t voussoirs PARAMETER(parameter_unit_one, 0, material_arch_units, "Number of wedges, 0 to derive an odd count from the course height");
    uint32_t kind WORD("Name of the kind the bricks of the ring are");
} material_arch;

typedef struct SUBJECT(variation) material_gathering {
    packed_float2 pack PARAMETER(parameter_unit_meter,
        0.0F,
        100.0F,
        "Length along a course and height of courses laid from one pack, counted in whole units, 0 where units were mixed one by one. A tile that holds fewer than three mixes them too")
        USUAL(0.0F, 3.0F);
    float likeness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Correlation of the units of one pack in their place in the batch, as in one part of a kiln");
    uint32_t open PARAMETER(parameter_unit_one, 0, 64, "Packs a layer takes units from at once, each unit from any of them, 0 for one after another") USUAL(1, 6);
} material_gathering;

typedef struct ROLE(finish, 1.0F) SUBJECT(pattern) material_units {
    simd_float2 size PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length and height of a unit, or of one step in a pattern of many sizes, 0 for one undivided piece");
    simd_float2 joint PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Width of the gap between units beside each other and between units above each other, where a joint of the bond states none")
        USUAL(0.0F, 0.02F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth of that gap where nothing fills it") USUAL(0.002F, 0.05F);
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the pattern counterclockwise on its wall, an arch in it staying upright");
    float breadth PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Depth of a unit into its wall, 0 for half its length less a joint, as a header needs");
    material_bond bond MEANING("Courses, leaves and drawings the units are laid in. Where it states a division it lays the units, and the cell and the tessellation are not read");
    material_cell cell MEANING("Pattern the units interlock in, read where the bond states no division");
    material_arch arch MEANING("Segmental or semicircular ring cut into the surrounding pattern");
    simd_float2 scatter PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Departure of corners the units share, in lengths and heights, neighbors staying joined");
    float stagger PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Largest departure of a whole straight course along its line, over the length of a unit") USUAL(0.0F, 0.25F);
    material_tessellation tessellation MEANING("Way the units lie where the bond states no division");

    material_tolerance tolerance;
    material_edge_section edge;
    material_crown crown MEANING("Shape of a face between its edges");
    simd_float2 lap PARAMETER(parameter_unit_radian, -0.5F, 0.5F, "Slope every unit leans at, its right end and its foot standing out over the next");
    simd_float2 origin PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Place of the first unit, to the right and up");
    packed_float3 cut PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Size of the raw block units are cut from, 0 leaving each where it lies");
    uint32_t turns PARAMETER(parameter_unit_one, 0, 4, "Ways a unit fits its place, each as likely");
    uint32_t divisions PARAMETER(parameter_unit_one, 0, material_unit_divisions, "Halvings of a block of random ashlar, 4 at most, or rings of setts in a fan");
    material_lot_rows lots MEANING("Lots the units come from, for every kind that names none of its own");
    material_gathering gathering MEANING("Packs the units came in, which the lots follow as far as each states");
    float margin PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Room a bond leaves at the edges of its wall, apart from its joints") USUAL(0.0F, 0.01F);
    material_unit_object_rows objects SUPPLIED("What belongs to each object a bond lies on");
    uint32_t seed SEED("Draw of the units");
#ifdef __METAL_VERSION__
    template <typename Distort = struct Unit_distortion>
    auto laid(const Surface_state held, const Distort distorted = {}) const -> Surface_state;

    auto bonded() const -> bool { return bond.divisions.count > 0U; }

    auto gaps() const -> float2 { return bonded() ? float2(bond.between(1U, joint).width) : joint; }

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

    auto start(const material_unit_object wall) const -> float2;

    auto set_out(const material_unit_object wall, const struct Bond_module module) const -> struct Set_out_wall;

    auto batch(const material_lot_rows from, const uint element, const uint object, const float2 place, const float2 period) const -> struct Unit_draw;

    auto named(const uint object, const uint instance) const -> uint { return (object | instance) != 0U ? metal::max(hashed(int4(int(object), int(instance), 0, 0), seed).x, 1U) : 0U; }

    [[gnu::always_inline]] auto drawn(const struct Unit_place unit, const material_unit_choice_rows choices, const uint object, const uint instance, const float2 period) const -> struct Unit_draw;

    auto pitch() const -> float2;

    auto steps() const -> Pattern_steps;

    auto spacings() const -> metal::array<Pattern_steps, material_stated_steps_limit>;

    auto module(const Pattern_period period) const -> struct Unit_module;
#endif
    STAGE
} material_units;

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float3 wall_axes(1.0F, -1.0F, 1.0F);

// --- [TYPES] ---------------------------------------------------------------------------

struct Unit_module {
    float2 pitch;
    float2 spare;
    Bond_module bond;
    Pattern_period course MEANING("Length of the tile along a course, 0 where none lies along one");
    Repeating_lattice tile;

    auto grain() const -> float2 { return pitch * 0x1p-11F; }

    auto place(const float4 reach) const -> float2 { return float2(metal::dot(reach.xy, pitch), metal::dot(reach.zw, pitch)); }

    auto homed(const Point_lanes own) const -> Point_lanes {
        const auto passed = [&](const int axis) {
            const float length = tile.period[axis];
            const float4 across = own.x * tile.laid[0][axis] + own.y * tile.laid[1][axis];
            return length > 0.0F ? length * metal::floor(across / length + 0x1p-14F) : float4(0.0F);
        };
        const float4 x = passed(0);
        const float4 y = passed(1);
        return own - Point_lanes{x * tile.stated[0].x + y * tile.stated[1].x, x * tile.stated[0].y + y * tile.stated[1].y};
    }

    auto address(const float2 own) const -> int2 { return lattice_at(tile.homed(own) / grain() + 0.5F).cell; }
};

struct Set_out_wall {
    material_unit_choice_rows choices;
    Bond_module module;
    Unit_box edges MEANING("What the bond fills, counted from where it starts");
    Unit_box rows MEANING("Where its rows begin and end, infinite along an axis whose edges saw them");
    float3 line MEANING("Place the first unit counts from");

    auto at(const float3 place) const -> Unit_place;

    template <typename State, typename Visit>
    [[gnu::always_inline]] auto swept(const float3 low, const float3 high, const int2 lanes, const State start, const Visit visit) const -> State {
        const auto inside = [&](const float3 place) { return metal::clamp(place, float3(edges.low) + line, float3(edges.high) + line); };
        return units_swept(inside(low), inside(high), lanes, start, [&](const float3 place) __attribute__((always_inline)) { return at(place); }, visit);
    }
};

struct Unit_draw {
    uint element MEANING("Identity the unit draws everything from");
    uint lot MEANING("Name of the lot it came from, 0 for none");
    float standing MEANING("Place within its batch from 0 to 1");
};

struct Unit_pose {
    uint4 words;
    float3 slab;
    float facing;
    float2 shift;
    float2 growth;
    float2 lean;
    float proud;
    metal::float2x2 turned;
};

struct Unit_distortion {
    float2 strain MEANING("Share of its length and height the unit lost, below 0 where it grew") = 0.0F;
    float2 curvature MEANING("Bend per meter along and across its face, above 0 where the middle stands proud") = 0.0F;
    float soundness MEANING("Resistance of its edge to breaking, 1 as the layout states it") = 1.0F;

    auto operator()(const Unit_identity, const float3, const float2) const -> Unit_distortion { return *this; }
};

struct Unit_contact {
    float distance = FLT_MAX;
    Surface_corner corner;
    float2 direction;
    float2 middle MEANING("Of the whole unit");
    float2 half_extent MEANING("Of the whole unit, its joints among it in a cell and left out in a bond");
    float2 axis;
    float2 sector;
    uint key MEANING("What its draws start from");
    Unit_identity own;
    float rise;
    Unit_distortion distortion;
    float2 joint MEANING("Width of its joints along and up");
    float4 piece MEANING("Lower and upper corner of what cuts left of it, from its middle, in a bond");
    float depth = INFINITY;
    float behind = 0.0F MEANING("Depth of what a cut left of it behind its laid face");
    float3 sides = 0.0F MEANING("Length, height and depth it was made with, 0 for a piece of a cell, whose face is its laid one");
    float course MEANING("Height from its bed to the bed above");
    float turn = 0.0F;
    int3 address;
    uint quarters = 0U;
    uint side = 0U MEANING("Joint it meets its neighbor across");
    uint sawn = 0U;
    bool finished = false MEANING("Joints left out of its half extent");
};

struct Unit {
    Surface_unit laid;
    Dual<2> edge;
    Dual<2> face;
    Surface_location stock;
    float2 setback;
    float open;
};

struct Unit_pair {
    Unit_contact first;
    Unit_contact second;

    [[gnu::always_inline]] auto met(const Unit_contact next) const -> Unit_pair {
        return next.distance < first.distance ? Unit_pair{next, first} : next.distance < second.distance ? Unit_pair{first, next} : *this;
    }
};

struct Arch_ring {
    Surface_location at;
    float2 crown;
    float radius;
    float width;
    float half_sweep;
    float rise;
    float half_span;
    float jamb;

    auto distance() const -> Dual<2> {
        const Dual<2> across = plane_axis(at, float2(1.0F, 0.0F));
        const Dual<2> up = plane_axis(at, float2(0.0F, 1.0F));
        const Dual<2> radial = length(across, up + radius);
        const float signed_distance = safe_div(across.value * across.value + up.value * (2.0F * radius + up.value), radial.value + radius);
        return with<&Dual<2>::value>(radial, signed_distance);
    }

    auto aperture(const Dual<2> radial) const -> Dual<2> {
        const Dual<2> across = abs(plane_axis(at, float2(1.0F, 0.0F))) - half_span;
        const Dual<2> above = plane_axis(at, float2(0.0F, 1.0F)) + rise;
        return jamb > 0.0F ? max(above.value >= 0.0F ? radial : across, -above - jamb) : Dual<2>(INFINITY);
    }

    auto band(const Dual<2> radial) const -> Dual<2> {
        const float2 shoulder = bearing(half_sweep);
        const Dual<2> side = abs(plane_axis(at, float2(1.0F, 0.0F))) * shoulder.x - (plane_axis(at, float2(0.0F, 1.0F)) + radius) * shoulder.y;
        return max(max(radial - width, -radial), side);
    }

    auto point(const float angle, const float outward) const -> float2 {
        const float reach = radius + outward;
        const float half_sine = metal::sin(0.5F * angle);
        return crown + float2(-reach * metal::sin(angle), outward - 2.0F * reach * half_sine * half_sine);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OUTLINES]

inline auto Surface_corner::rounded(const float mean) const -> Surface_corner { return with<&Surface_corner::radius>(*this, metal::max(radius, metal::min(draw * mean, limit))); }

inline auto Surface_corner::distance() const -> Dual<2> { return Outline_corner{across.field(), along.field(), tangent.field()}.rounded(radius); }

[[gnu::always_inline]] static inline auto unit_corner(const Outline_corner corner, const uint2 words, const float2 half_extent) -> Surface_corner {
    const float draw = -metal::log(unit_draws(pcg(uint3(words, corner.index))).x);
    return {corner.across, corner.along, corner.tangent, draw, metal::min(half_extent.x, half_extent.y) * float(corner.tangent.value > 0.0F), 0.0F, 1.0F};
}

template <typename Inset>
static inline auto unit_box(const Surface_location at, const float2 half_extent, const Inset inset, const uint2 words) -> Surface_corner {
    const bool2 beyond = at.point.xy >= 0.0F;
    const float2 side = metal::select(float2(-1.0F), float2(1.0F), beyond);
    const float2 across(side.x, 0.0F);
    const float2 up(0.0F, side.y);
    const Dual<2> x = plane_axis(at, across) + (inset(varying_direction(across, 0.0F)) - half_extent.x);
    const Dual<2> y = plane_axis(at, up) + (inset(varying_direction(up, 0.0F)) - half_extent.y);
    return unit_corner({max(x, y), x.value >= y.value ? y : x, 1.0F, uint(beyond.x) + 2U * uint(beyond.y)}, words, half_extent);
}

// --- [FACE_PROFILES]

static inline auto unit_coverage(const Dual<2> edge, const float blend = 0.0F) -> Dual<2> { return shape_coverage(edge, metal::sqrt(blend * blend + metal::max(edge.slope_variance(), 0.0F))); }

[[gnu::always_inline]] static inline auto broken_off(const Surface_state held, const Chipped chip) -> Surface_state { return chip.marked(held).raised(-chip.loss); }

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

inline auto material_edge_section::fall(const Dual<2> across) const -> Dual<2> {
    const auto bevel = [&] { return Sampled_section<Eased_shape>{{metal::max(fullness, 0.1F)}}(1.0F + across / width); };
    return (depth > 0.0F && width > 0.0F ? bevel() : unit_coverage(-across)) * -depth;
}

inline auto material_crown::raised(const Surface_location within, const float2 half_extent) const -> Dual<2> {
    const auto arched = [&](const float height, const Dual<2> across, const uint count) {
        return repeated(crowned(fullness), 2.0F / share, -1.0F / share)((across * float(count) + float(count - 1U)) / share) * height;
    };
    const Dual<2> along = plane_axis(within, float2(1.0F, 0.0F)) * (1.0F / half_extent.x);
    const Dual<2> up = plane_axis(within, float2(0.0F, 1.0F)) * (1.0F / half_extent.y);
    return (rise.x != 0.0F ? arched(rise.x, along, metal::max(rolls, 1U)) : Dual<2>()) + (rise.y != 0.0F ? arched(rise.y, up, 1U) : Dual<2>());
}

// --- [SIDES]

MEANING("Side of a box that faces the eye, by the size of its normal along each axis: 0 its front, 1 an end, 2 its top or bottom") static inline auto side_in_view(const float3 normal) -> uint {
    return normal.x > metal::max(normal.y, normal.z) ? 1U : normal.y > normal.z ? 2U : 0U;
}

MEANING("Side of a unit that shows a face of a given length and height, whichever way it lies: 0 the laid face, 1 an end, 2 a bed") static inline auto side_made(const float3 sides, const float2 seen)
    -> uint {
    const auto ordered = [](const float2 pair) { return metal::log(float2(metal::min(pair.x, pair.y), metal::max(pair.x, pair.y))); };
    const auto missed = [&](const float2 pair) { return metal::length_squared(ordered(seen) - ordered(pair)); };
    const float3 by(missed(sides.xy), missed(sides.zy), missed(sides.xz));
    return by.x <= metal::min(by.y, by.z) ? 0U : by.y <= by.z ? 1U : 2U;
}

MEANING("Whether a place counted from the middle of a unit turned about its height lies on its laid face, before the arris, or on the end beyond it") static inline auto on_laid_side(
    const float turn, const float along, const float half_extent) -> bool {
    return along * metal::copysign(1.0F, turn) + half_extent * metal::cos(2.0F * turn) >= 0.0F;
}

// --- [PLACEMENT]

inline auto material_tolerance::posed(const uint4 words, const float2 slack) const -> Unit_pose {
    const uint4 further = pcg(words);
    const float4 set = normal_quantile(unit_draws(words));
    const float4 leant = normal_quantile(unit_draws(further));
    const float4 taken = unit_draws(pcg(further));
    return {words, taken.xyz, taken.w, metal::clamp(set.xy * shift, -slack, slack), 0.5F * set.zw * size, leant.yz * tilt, leant.w * thickness, rotation(leant.x * turn)};
}

static inline auto swayed(const material_tolerance tolerance, const float2 period, const uint field, const Surface_location at) -> Surface_location {
    constexpr uint waves = 4U;

    struct Sway {
        float2 offset;
        metal::float2x2 strain;
    };

    const auto swing = [&](const uint index, const Sway held) {
        const float4 draw = unit_draws(int4(int(index), 0, 0, 0), field);
        const float2 requested = (2.0F * draw.xy - 1.0F) / tolerance.span;
        const float2 frequency = metal::select(requested, metal::rint(requested * period) / metal::max(period, FLT_MIN), period > 0.0F);
        const float2 turned = bearing(math_tau * (metal::dot(frequency, at.point.xy) + draw.z));
        const float2 rate = math_tau * float2(-turned.y, turned.x);
        return Sway{held.offset + turned, held.strain + metal::float2x2(rate * frequency.x, rate * frequency.y)};
    };
    const auto moved = [&] {
        const Sway sway = fold(Steps<waves>(), Sway{float2(0.0F), metal::float2x2(0.0F)}, swing);
        const float amplitude = tolerance.drift * metal::sqrt(2.0F / float(waves));
        const auto stretched = [&](const float3 step) { return float3(step.xy + amplitude * (sway.strain * step.xy), step.z); };
        return Surface_location{float3(at.point.xy + amplitude * sway.offset, at.point.z), stretched(at.dx), stretched(at.dy), at.outward};
    };
    return tolerance.drift * tolerance.span > 0.0F ? moved() : at;
}

static inline auto turned_by(const metal::float2x2 frame, const Surface_location at) -> Surface_location {
    const auto turn = [&](const float3 step) { return float3(frame * step.xy, step.z); };
    return {turn(at.point), turn(at.dx), turn(at.dy), at.outward};
}

static inline auto outline_variation(const material_tolerance tolerance, const float2 period, const Surface_location at, const uint seed) -> Dual_vector<2, 2> {
    const auto drawn = [&] {
        const float reach = metal::max(tolerance.reach, finest_relief);
        const float detail = metal::log2(reach / finest_relief);
        const float keep = tolerance.raggedness;
        const metal::float2x2 pixel(at.dx.xy, at.dy.xy);
        const auto field = [&](const int lane) {
            const auto wave = fbm(branch(seed, uint(lane)), {.detail = detail, .roughness = keep, .lacunarity = 2.0F}).repeating(period, reach);
            return wave(at.point.xy, pixel).pulled_back(pixel) * tolerance.wander;
        };
        return Dual_vector<2, 2>::made(field);
    };
    return tolerance.wander * tolerance.reach > 0.0F ? drawn() : Dual_vector<2, 2>{};
}

template <typename Distort>
struct Unit_layout {
    static constexpr constant bool uniform = metal::is_same_v<Distort, Unit_distortion>;
    const material_units& units;
    Unit_module grid;
    Surface_location at;
    float margin;
    Distort distorted;
    Dual_vector<2, 2> variation;
    uint object MEANING("Number its draws take in, of the object and the instance");
    uint instance;
    float2 start;

    // --- [ADDRESSES]

    auto named(const int4 name) const -> uint { return mixed_cell(cell_root(units.seed), as_type<uint4>(name)); }

    auto drawing(const uint key) const -> uint { return object != 0U ? mixed_word(key + object) : key; }

    auto words(const uint key) const -> uint4 { return cell_words(drawing(key)); }

    auto draws(const int4 name) const -> float4 { return unit_draws(words(named(name))); }

    auto identified(const uint key, const uint kind, const float2 middle) const -> Unit_identity {
        const Unit_draw drawn = units.batch(units.lots, metal::max(words(key).x, 1U), object, float2(grid.address(middle)) * 0x1p-11F, grid.tile.period);
        return {drawn.element, metal::max(key, 1U), kind, drawn.lot, drawn.standing};
    }

    auto numbered(const uint kind) const -> uint {
        return units.bonded() ? row_named<&material_unit_kind::name>(units.bond.kinds, kind)
                              : fold(Steps<material_cell_units>(), 0U, [](const uint, const uint held) { return held + 1U; }, [&](const uint held) { return units.cell.parts[held].kind != kind; });
    }

    auto centered(const float2 middle) const -> float3 { return float3(start + grid.tile.laid * grid.tile.homed(middle), 0.0F); }

    auto departed(const float2 place) const -> float2 {
        const auto moved = [&] { return place + units.scatter * grid.pitch * (2.0F * draws(int4(grid.address(place), 0, 1)).xy - 1.0F); };
        return metal::any(units.scatter > 0.0F) ? moved() : place;
    }

    // --- [CANDIDATES]

    auto near(const float2 middle, const float2 half_extent) const -> bool { return metal::all(metal::abs(at.point.xy - middle) <= half_extent + margin); }

    struct Run {
        int first;
        uint count;

        static auto within(const float2 range) -> Run {
            const float first = metal::max(metal::ceil(range.x), metal::rint(0.5F * (range.x + range.y)) - 0.5F * float(material_unit_window));
            return metal::isfinite(first) ? Run{int(first), Steps<material_unit_window>(metal::floor(range.y) - first + 1.0F).count} : Run{};
        }
    };

    struct Place {
        int4 name;
        uint kind;
        float2 middle;
        float2 half_extent;
        float2 axis;
        uint corners = 0U;
        metal::array<float3, 4> sett = {};
        Dual<2> cover = -INFINITY;
        float2 sector = 0.0F;
        float rise = 0.0F;

        [[gnu::always_inline]] static auto boxed(const int4 name, const uint kind, const float2 low, const float2 high) -> Place {
            const float2 size = metal::abs(high - low);
            return {name, kind, 0.5F * (low + high), 0.5F * size, size.x >= size.y ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F)};
        }

        [[gnu::always_inline]] static auto wedge_shaped(const int4 name,
            const uint kind,
            const float2 center,
            const float2 radial,
            const float inner,
            const float width,
            const float half_angle,
            const bool upright,
            const Dual<2> cover = -INFINITY) -> Place {
            const float2 tangent(-radial.y, radial.x);
            const float bulge = metal::tan(0.5F * half_angle);
            const float sine = metal::sin(half_angle);
            const float sag = bulge * sine;
            const float outer = inner + width;
            const float2 extent(0.5F * width + inner * sag, outer * sine);
            const float2 far = center + radial * (0.5F * width - outer * sag);
            const float2 near = center - radial * extent.x;
            const float2 outside = tangent * extent.y;
            const float2 inside = tangent * (inner * sine);
            return {
                .name = name,
                .kind = kind,
                .middle = center,
                .half_extent = metal::abs(radial) * extent.x + metal::abs(tangent) * extent.y,
                .axis = upright ? radial : tangent,
                .corners = inner > 0.0F ? 4U : 3U,
                .sett = {{float3(far - outside, bulge), float3(far + outside, 0.0F), float3(near + inside, inner > 0.0F ? -bulge : 0.0F), float3(near - inside, 0.0F)}},
                .cover = cover,
                .sector = upright ? extent : extent.yx
            };
        }
    };

    struct Projection {
        Unit_pose pose;
        Surface_location local;
    };

    [[gnu::always_inline]] auto projected(const uint key, const float2 middle, const float2 joint) const -> Projection {
        const Unit_pose pose = units.tolerance.posed(cell_words(key), 0.5F * joint);
        return {pose, turned_by(metal::transpose(pose.turned), at.shifted(float3(-middle, 0.0F)).shifted(float3(-pose.shift, 0.0F)))};
    }

    struct Fit {
        metal::float2x2 axes;
        float2 half_extent;
        float2 interval;
        float2 setback;
    };

    static auto spanned(const metal::float2x2 frame, const float2 size) -> float2 { return metal::max(metal::abs(frame[0]) * size.x + metal::abs(frame[1]) * size.y, finest_relief); }

    auto fitted(const float2 axis, const float2 half_extent, const float2 sector, const float2 strain, const float2 joint) const -> Fit {
        const metal::float2x2 axes = rotation(axis);
        const float2 whole = sector.x > 0.0F ? metal::max(sector, finest_relief) : spanned(metal::transpose(axes), half_extent);
        const float2 interval(metal::length(axes[0] * joint), metal::length(axes[1] * joint));
        return {axes, whole, interval, grid.spare + strain * metal::max(2.0F * whole - interval - grid.spare, 0.0F)};
    }

    [[gnu::always_inline]] auto contact(const Unit_pair held, const uint key, const Place place, const Projection view, const Closed_outline outline) const -> Unit_pair {
        const Unit_pose pose = view.pose;
        const Unit_identity own = identified(key, place.kind, place.middle);
        const Unit_distortion distortion = distorted(own, centered(place.middle), grid.tile.period);
        const Fit fit = fitted(place.axis, place.half_extent, place.sector, distortion.strain, units.gaps());
        const auto inset = [&](const Dual_vector<2, 2> normal) {
            const Dual<2> shrinkage = abs(dot(normal, fit.axes[0])) * fit.setback.x + abs(dot(normal, fit.axes[1])) * fit.setback.y;
            return 0.5F * (length(normal * units.gaps()) + shrinkage) - abs(normal[0]) * pose.growth.x - abs(normal[1]) * pose.growth.y;
        };
        const Surface_corner sides =
            place.corners > 0U ? unit_corner(outline.corner(view.local, place.corners, inset), pose.words.xy, place.half_extent) : unit_box(view.local, place.half_extent, inset, pose.words.xy);
        const Surface_corner corner = sides.rounded(units.edge.corner);
        const float2 direction = bearing(math_tau * unit_draws(pose.words).w);
        const float distance = corner.distance().value + metal::dot(variation.value(), direction);
        const bool clipped = place.cover.value >= distance;
        return held.met({
            .distance = metal::max(place.cover.value, distance),
            .corner = clipped ? Surface_corner{.across = place.cover} : corner,
            .direction = clipped ? float2(0.0F) : direction,
            .middle = place.middle,
            .half_extent = place.half_extent,
            .axis = place.axis,
            .sector = place.sector,
            .key = drawing(key),
            .own = own,
            .rise = place.rise,
            .distortion = distortion,
            .joint = units.gaps(),
            .sides = units.bonded() ? units.sides() : float3(0.0F),
            .course = grid.pitch.y,
            .address = int3(int2(metal::floor(grid.tile.homed(place.middle) / grid.pitch)), 0),
            .sawn = uint(clipped),
        });
    }

    [[gnu::always_inline]] auto met(const Unit_pair held, const Place place) const -> Unit_pair {
        const auto evaluated = [&] {
            const uint key = named(place.name);
            const Projection view = projected(drawing(key), place.middle, units.gaps());
            const auto corner = [&](const uint index) { return place.sett[index]; };
            return contact(held, key, place, view, Closed_outline::traced(Steps<4U>(place.corners), corner, view.local.point.xy + place.middle));
        };
        return near(place.middle, place.half_extent) && place.cover.value < margin ? evaluated() : held;
    }

    [[gnu::always_inline]] auto finished(const Unit_contact found) const -> Unit {
        const Projection view = projected(found.key, found.middle, found.joint);
        const Unit_pose pose = view.pose;
        const Surface_location local = view.local;
        const float2 place = grid.tile.homed(found.middle);
        const float2 inside = found.finished ? float2(0.0F) : found.joint;
        const Fit fit = fitted(found.axis, found.half_extent, found.sector, found.distortion.strain, inside);
        const metal::float2x2 framed = metal::transpose(fit.axes);
        const metal::float2x2 turn = rotation(math_tau * (metal::floor(pose.facing * float(units.turns)) / float(metal::max(units.turns, 1U)) + 0.25F * float(found.quarters)));
        const metal::float2x2 seated = turn * framed;
        const metal::float2x2 unseated = metal::transpose(seated);
        const Surface_location within = turned_by(seated, local);
        const Surface_location seat = within.shifted(float3(seated * place, 0.0F)) * wall_axes;
        const float2 laid = 2.0F * found.half_extent + found.joint - inside;
        const float2 taken = metal::saturate((2.0F * fit.half_extent - fit.interval - fit.setback) / spanned(framed, laid));
        const float2 growth(metal::dot(metal::abs(fit.axes[0]), pose.growth), metal::dot(metal::abs(fit.axes[1]), pose.growth));
        const float2 solid = metal::max(fit.half_extent - 0.5F * (fit.interval + fit.setback) + growth, finest_relief);
        const float2 bow = 0.5F * found.distortion.curvature * solid * solid;
        const auto crowned = [&] {
            const Surface_location face = turned_by(framed, local);
            const material_crown warp{.rise = bow, .fullness = 2.0F, .share = 1.0F, .rolls = 1U};
            return (units.crown.rolls > 0U ? units.crown.raised(face, fit.half_extent) : Dual<2>()) + warp.raised(face, fit.half_extent);
        };
        const float2 span = local.span().xy * 0.5F / metal::max(found.half_extent, finest_relief);
        const float visible = frequency_clamp(metal::max(span.x, span.y));
        const Dual<2> arris = arris_fall(found.turn, plane_axis(local, float2(1.0F, 0.0F)), found.half_extent.x);
        const Dual<2> leaned = plane_axis(local, units.lap * float2(1.0F, -1.0F) + pose.lean) + pose.proud - arris;
        const Dual<2> face = leaned * visible + hidden(leaned, 1.0F, visible) + found.rise;
        const Surface_location square = turned_by(framed, local);
        const float3 whole(2.0F * fit.half_extent - fit.interval, found.depth);
        const uint facing = side_in_view(metal::abs(square.normal()));
        const float2 shown = facing == 0U ? whole.xy : facing == 1U ? whole.zy : whole.xz;
        const auto cut_open = [&] {
            const auto inward = [&](const float2 axis) { return 0.5F * metal::dot(whole.xy, axis) - abs(plane_axis(square, axis)); };
            const Dual<2> back = abs(square.along(float3(0.0F, 0.0F, 1.0F))) + found.behind;
            return max(min(min(inward(float2(1.0F, 0.0F)), inward(float2(0.0F, 1.0F))), min(back, whole.z - back)), 0.0F);
        };
        const bool opened = facing == 0U ? found.behind > finest_relief : found.sawn != 0U;
        return {
            Surface_unit{
                .own = found.own,
                .within = within,
                .half_extent = float3(spanned(turn, solid), 0.5F * found.depth),
                .center = centered(found.middle),
                .along = float3(safe_normalize(grid.tile.laid * (pose.turned * unseated[0])), 0.0F),
                .period = grid.tile.period,
                .address = found.address,
                .course = grid.tile.laid * float2(0.0F, found.course),
                .projection = found.rise,
                .sawn = found.sawn,
                .face = found.turn != 0.0F && facing == 0U                                     ? uint(!on_laid_side(found.turn, local.point.x, found.half_extent.x))
                        : metal::all(found.sides > 0.0F) && metal::all(metal::isfinite(shown)) ? side_made(found.sides, shown)
                                                                                               : facing,
                .joint = units.bonded() ? row_at(units.bond.joints, found.side).name : 0U,
                .broken = opened ? Dual<2>(1.0F) : Dual<2>(),
                .break_depth = opened ? cut_open() : Dual<2>()
            },
            found.corner.distance() + dot(variation, found.direction),
            face + (units.crown.rolls > 0U || metal::any(bow != 0.0F) ? crowned() : Dual<2>()),
            seat.shifted((pose.slab - 0.5F) * float3(units.cut)),
            fit.setback,
            1.0F - taken.x * taken.y
        };
    }

    // --- [BOND]

    struct Laid_bond {
        Unit_pair pair;
        Dual<2> opening = INFINITY;
    };

    [[gnu::always_inline]] auto clay(const Set_out_wall wall, const Unit_place unit, const Dual<2> trim) const -> Unit_contact {
        const float3 low(unit.whole.low);
        const float3 high(unit.whole.high);
        const float2 middle = 0.5F * (low + high).xy;
        const float2 half_extent = 0.5F * (high - low).xy;
        const float4 piece(float3(unit.piece.low).xy - middle, float3(unit.piece.high).xy - middle);
        const bool4 sawn(piece.xy > -half_extent, piece.zw < half_extent);
        const uint2 before(unit.low_joints[0], unit.low_joints[1]);
        const uint2 after(unit.high_joints[0], unit.high_joints[1]);
        const float2 joint = float3(unit.nominal.high).xy - float3(unit.nominal.low).xy - piece.zw + piece.xy;
        const material_unit_kind kind = row_at(units.bond.kinds, unit.kind);

        const bool turned = units.angle != 0.0F && metal::any(grid.tile.period > 0.0F);
        const Unit_place home = turned ? wall.at(float3(grid.tile.homed(middle), 0.0F)) : unit;
        const Unit_draw drawn = units.drawn(home, wall.choices, object, instance, grid.tile.period);
        const uint place = metal::max(hashed(int4(int3(home.address), 0), units.seed).x, 1U);
        const Unit_identity own{drawn.element, place, kind.name, drawn.lot, drawn.standing};

        const Projection view = projected(drawn.element, middle, joint);
        const Unit_distortion distortion = distorted(own, centered(middle), grid.tile.period);
        const float2 axis = half_extent.x >= half_extent.y ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F);
        const Fit fit = fitted(axis, half_extent, 0.0F, distortion.strain, 0.0F);
        const float2 offset = 0.5F * (piece.xy + piece.zw);
        const Surface_location seen = view.local.shifted(float3(-offset, 0.0F));
        const auto cut = [&](const float2 side) { return metal::any(metal::select(sawn.xy, sawn.zw, side > 0.0F) && side != 0.0F); };
        const auto inset = [&](const Dual_vector<2, 2> normal) {
            const Dual<2> shrinkage = abs(dot(normal, fit.axes[0])) * fit.setback.x + abs(dot(normal, fit.axes[1])) * fit.setback.y;
            const Dual<2> fired = 0.5F * shrinkage - abs(normal[0]) * view.pose.growth.x - abs(normal[1]) * view.pose.growth.y;
            return cut(normal.value()) ? dot(normal, view.pose.shift) : fired;
        };
        const float2 left = 0.5F * (piece.zw - piece.xy);
        const Surface_corner corner = unit_box(seen, left, inset, view.pose.words.xy).rounded(units.edge.corner);
        const float2 past = metal::abs(seen.point.xy) - left;
        const int nearest = past.x >= past.y ? 0 : 1;
        const bool later = seen.point[nearest] >= 0.0F;
        const bool straight = (later ? sawn.zw : sawn.xy)[nearest];
        const float2 direction = straight ? float2(0.0F) : bearing(math_tau * unit_draws(view.pose.words).w);
        const float distance = corner.distance().value + metal::dot(variation.value(), direction);
        const bool clipped = trim.value >= distance;
        return {
            .distance = metal::max(trim.value, distance),
            .corner = clipped ? Surface_corner{.across = trim} : corner,
            .direction = clipped ? float2(0.0F) : direction,
            .middle = middle,
            .half_extent = half_extent,
            .axis = axis,
            .sector = 0.0F,
            .key = drawn.element,
            .own = own,
            .rise = unit.projection,
            .turn = kind.turn,
            .distortion = distortion,
            .joint = joint,
            .piece = piece,
            .depth = high.z - low.z,
            .behind = float(unit.piece.low[2]) - low.z,
            .sides = units.sides(unit.size),
            .course = high.y - low.y + 2.0F * (unit.nominal.high[1] - unit.piece.high[1]),
            .address = int3(home.address),
            .quarters = unit.quarters,
            .side = later ? after[nearest] : before[nearest],
            .sawn = uint(clipped || straight),
            .finished = true,
        };
    }

    [[gnu::always_inline]] auto bonded(const Set_out_wall wall, const Dual<2> trim) const -> Laid_bond {
        const auto met = [&](const Laid_bond held, const Unit_place unit) __attribute__((always_inline)) {
            const auto opened = [&] {
                const float2 low = 2.0F * float3(unit.nominal.low).xy - float3(unit.piece.low).xy;
                const float2 high = 2.0F * float3(unit.nominal.high).xy - float3(unit.piece.high).xy;
                const auto beyond = [&](const float2 axis) { return abs(plane_axis(at, axis) - 0.5F * metal::dot(low + high, axis)) - 0.5F * metal::dot(high - low, axis); };
                return with<&Laid_bond::opening>(held, min(held.opening, max(beyond(float2(1.0F, 0.0F)), beyond(float2(0.0F, 1.0F)))));
            };
            const auto laid = [&] { return with<&Laid_bond::pair>(held, held.pair.met(clay(wall, unit, trim))); };
            switch (row_at(units.bond.kinds, unit.kind).vacancy) {
            case material_vacancy_none:
                return laid();
            case material_vacancy_joint:
                return held;
            case material_vacancy_open:
                return opened();
            }
        };
        return wall.swept(float3(at.point.xy - margin, 0.0F), float3(at.point.xy + margin, 0.0F), int2(0, 1), Laid_bond{}, met);
    }

    // --- [CELL]

    static auto span(const float offset, const float step, const float reach) -> float2 {
        const float2 ends = safe_div(offset + float2(-reach, reach), float2(step));
        return step == 0.0F ? float2(-INFINITY, INFINITY) : float2(metal::min(ends.x, ends.y), metal::max(ends.x, ends.y));
    }

    struct Row {
        float2 from;
        int first;
        uint count;
    };

    struct Cell_part {
        uint index;
        uint first;
        uint count;
        metal::float2x2 step;

        auto end() const -> uint { return first + count; }
    };

    struct Repeating_unit {
        float2 middle;
        float2 half_extent;
        Run rows;
    };

    auto part_at(const uint index, const uint first) const -> Cell_part {
        const material_cell_part part = units.cell.parts[index];
        const float own = metal::dot(float2(part.pitch), grid.pitch);
        const float closed = Lattice_repeat::fitted(grid.course, float2(own)).pitch.x;
        const float2 up = grid.place(float4(units.cell.up));
        const metal::float2x2 step(own > 0.0F ? float2(closed, 0.0F) : grid.place(float4(units.cell.along)), own > 0.0F ? float2(0.0F, up.y) : up);
        return {index, first, metal::min(part.sides, uint(material_cell_corners) - first), step};
    }

    auto corner(const Cell_part part, const uint next) const -> float2 { return grid.place(float4(units.cell.corners[part.first + next].reach)); }

    auto bounds(const Cell_part part, const uint index, const float4 box) const -> float4 {
        const float2 point = corner(part, index);
        const float bulge = part.count > 2U ? units.cell.corners[part.first + index].bulge : 0.0F;
        const auto bent = [&] {
            const float2 chord = corner(part, (index + 1U) % part.count) - point;
            const float2 sag = 0.5F * bulge * float2(chord.y, -chord.x);
            const float2 scatter = metal::abs(bulge) * (units.scatter * grid.pitch).yx;
            return float4(metal::min(point, point + chord) + metal::min(sag, 0.0F) - scatter, metal::max(point, point + chord) + metal::max(sag, 0.0F) + scatter);
        };
        const float4 side = bulge != 0.0F ? bent() : float4(point, point);
        return float4(metal::min(box.xy, side.xy), metal::max(box.zw, side.zw));
    }

    auto enclosed(const Cell_part part, const float4 box) const -> Repeating_unit {
        const float2 middle = 0.5F * (box.xy + box.zw);
        const float2 half_extent = 0.5F * (box.zw - box.xy) + units.scatter * grid.pitch;
        const float step_area = wedge(part.step[0], part.step[1]);
        const Run rows =
            part.count > 1U && step_area != 0.0F ? Run::within(span(wedge(part.step[0], at.point.xy - middle), step_area, metal::dot(metal::abs(part.step[0].yx), half_extent + margin))) : Run{};
        return {middle, half_extent, rows};
    }

    auto course(const Cell_part part, const Repeating_unit unit, const uint next) const -> Row {
        const float2 laid = float(unit.rows.first + int(next)) * part.step[1];
        const auto staggered = [&] { return laid + float2(units.stagger * grid.pitch.x * (2.0F * draws(int4(grid.address(float2(0.0F, unit.middle.y + laid.y)), 0, 6)).x - 1.0F), 0.0F); };
        const float2 from = units.stagger > 0.0F && part.step[0].y == 0.0F ? staggered() : laid;
        const float2 offset = at.point.xy - unit.middle - from;
        const float2 reach = unit.half_extent + margin;
        const float2 across = span(offset.x, part.step[0].x, reach.x);
        const float2 along = span(offset.y, part.step[0].y, reach.y);
        const Run columns = Run::within(float2(metal::max(across.x, along.x), metal::min(across.y, along.y)));
        return {from, columns.first, columns.count};
    }

    [[gnu::always_inline]] auto place_unit(const Cell_part part, const Repeating_unit unit, const float2 moved, const Dual<2> trim) const -> Place {
        const float2 center = unit.middle + moved;
        const material_cell_part details = units.cell.parts[part.index];
        const int4 name(grid.address(center), int(part.index), 0);
        const float2 low = corner(part, 0U) + moved;
        const float2 high = corner(part, 1U) + moved;
        const auto place_rectangle = [&] {
            return Place::boxed(name,
                details.kind,
                float2(departed(float2(low.x, center.y)).x, departed(float2(center.x, low.y)).y),
                float2(departed(float2(high.x, center.y)).x, departed(float2(center.x, high.y)).y));
        };
        const Place placed = part.count == 2U ? place_rectangle() : Place{name, details.kind, center, unit.half_extent, safe_normalize(high - low), part.count};
        return with<&Place::rise, &Place::cover>(placed, details.rise, trim);
    }

    // --- [REPEATED_OUTLINES]

    struct Impression {
        float distance = FLT_MAX;
        uint index;
        uint first;
        float2 middle;
        float2 half_extent;
        float2 moved;
    };

    struct Nearest {
        Impression first;
        Impression second;
        Impression third;

        [[gnu::always_inline]] auto met(const Impression next) const -> Nearest {
            const auto last = [&](const Impression passed) { return uniform ? Impression{} : passed; };
            return next.distance < first.distance    ? Nearest{next, first, last(second)}
                   : next.distance < second.distance ? Nearest{first, next, last(second)}
                   : next.distance < third.distance  ? Nearest{first, second, last(next)}
                                                     : *this;
        }
    };

    struct Impressions {
        Point_lanes center;
        Point_lanes extent;
        Point_lanes axis;
        Point_lanes local;
        Point_lanes growth;
        uint4 keys;
    };

    auto cell_keys(const Point_lanes points, const uint index, const uint kind) const -> uint4 {
        const Point_lanes place = grid.homed(points);
        const auto cells = [&](const float4 along, const int axis) { return wrap_hash_cell<uint4>(metal::floor(along / grid.grain()[axis] + 0.5F)); };
        const uint4 across = mixed_word(cell_root(units.seed) + cells(place.x, 0));
        const uint4 up = mixed_word(across + cells(place.y, 1));
        const uint4 keys = mixed_word(mixed_word(up + index) + kind);
        return object != 0U ? mixed_word(keys + object) : keys;
    }

    auto displaced(const Point_lanes points, const int axis) const -> float4 {
        const float4 position = axis == 0 ? points.x : points.y;
        const auto moved = [&] { return position + units.scatter[axis] * grid.pitch[axis] * (2.0F * unit_draws(cell_word(cell_keys(points, 0U, 1U), axis)) - 1.0F); };
        return units.scatter[axis] > 0.0F ? moved() : position;
    }

    [[gnu::always_inline]] auto impressions(const Cell_part part, const Repeating_unit unit, const Point_lanes moved) const -> Impressions {
        const Point_lanes middle = moved + unit.middle;
        const uint4 keys = cell_keys(middle, part.index, 0U);
        const float2 low = corner(part, 0U);
        const float2 high = corner(part, 1U);
        const auto rectangle = [&] {
            const auto limit = [&](const float2 end) { return Point_lanes{displaced(moved + float2(end.x, unit.middle.y), 0), displaced(moved + float2(unit.middle.x, end.y), 1)}; };
            const Point_lanes a = limit(low);
            const Point_lanes b = limit(high);
            const Point_lanes size{metal::abs(b.x - a.x), metal::abs(b.y - a.y)};
            return Impressions{(a + b) * 0.5F, size * 0.5F, {float4(size.x >= size.y), float4(size.x < size.y)}, {}, {}, keys};
        };
        const auto polygon = [&] { return Impressions{middle, Point_lanes::along(unit.half_extent, 1.0F), Point_lanes::along(safe_normalize(high - low), 1.0F), {}, {}, keys}; };
        const Impressions shape = part.count == 2U ? rectangle() : polygon();
        const auto spread = [&](const int axis) { return normal_quantile(unit_draws(cell_word(keys, axis))); };
        const auto shifted = [&](const int axis) {
            const float slack = 0.5F * units.joint[axis];
            return metal::clamp(spread(axis) * units.tolerance.shift[axis], -slack, slack);
        };
        const Point_lanes relative{at.point.x - shape.center.x - shifted(0), at.point.y - shape.center.y - shifted(1)};
        const uint4 angles = lanes_of<4, uint>([&](const int lane) { return pcg(cell_words(keys[lane])).x; });
        const float4 turn = normal_quantile(unit_draws(angles)) * units.tolerance.turn;
        const Point_lanes axis{metal::cos(turn), metal::sin(turn)};
        const Point_lanes local{relative.dot(axis), axis.dot(relative.turned())};
        const Point_lanes growth{0.5F * spread(2) * units.tolerance.size.x, 0.5F * spread(3) * units.tolerance.size.y};
        return with<&Impressions::local, &Impressions::growth>(shape, local, growth);
    }

    auto shared_strain() const -> float2 {
        if constexpr (uniform) {
            return distorted.strain;
        } else {
            return 0.0F;
        }
    }

    auto distances(const Impressions& shape, const Outline_lanes& contour, const uint count) const -> float4 {
        const float2 strain = shared_strain();
        const float4 along = metal::abs(shape.axis.x);
        const float4 across = metal::abs(shape.axis.y);
        const Point_lanes widths = Point_lanes{(along * shape.extent.x + across * shape.extent.y) * strain.x, (across * shape.extent.x + along * shape.extent.y) * strain.y} * 2.0F + grid.spare;
        const auto radius = [&](const uint4 index) {
            const uint4 words = lanes_of<4, uint>([&](const int lane) { return pcg(uint3(cell_words(shape.keys[lane]).xy, index[lane])).x; });
            return metal::min(-units.edge.corner * metal::log(unit_draws(words)), metal::min(shape.extent.x, shape.extent.y));
        };
        const auto rectangle = [&] {
            const float4 x = metal::abs(shape.local.x) + (0.5F * (units.joint.x + shape.axis.x * widths.x + shape.axis.y * widths.y) - shape.growth.x - shape.extent.x);
            const float4 y = metal::abs(shape.local.y) + (0.5F * (units.joint.y + shape.axis.y * widths.x + shape.axis.x * widths.y) - shape.growth.y - shape.extent.y);
            const float4 round = radius(uint4(shape.local.x >= 0.0F) + 2U * uint4(shape.local.y >= 0.0F));
            const Point_lanes from{x + round, y + round};
            return metal::select(metal::max(x, y), from.length() - round, metal::min(x, y) > -round);
        };
        const auto polygon = [&] {
            const auto inset = [&](const Point_lanes normal) {
                const Point_lanes joint{normal.x * units.joint.x, normal.y * units.joint.y};
                const float4 stock = metal::abs(normal.dot(shape.axis)) * widths.x + metal::abs(shape.axis.dot(normal.turned())) * widths.y;
                return 0.5F * (joint.length() + stock) - metal::abs(normal.x) * shape.growth.x - metal::abs(normal.y) * shape.growth.y;
            };
            const Side_lanes a = contour.first;
            const Side_lanes b = contour.second;
            const float4 first = inset(a.normal);
            const float4 second = inset(b.normal);
            const float4 plain = first + metal::select(float4(1.0F), float4(-1.0F), contour.inside) * metal::sqrt(a.squared);
            const bool4 ahead = (a.index + 1U) % count == b.index;
            const bool4 behind = (b.index + 1U) % count == a.index;
            const float4 sine = a.normal.dot(b.normal.turned());
            const float4 cosine = metal::clamp(a.normal.dot(b.normal), -1.0F, 1.0F);
            const bool4 cornered = (ahead && sine > metal::sqrt(FLT_EPSILON)) || (behind && sine < -metal::sqrt(FLT_EPSILON));
            const float4 round = radius(metal::select(b.index, a.index, ahead));
            const float4 x = a.level + first + round;
            const float4 y = b.level + second + round;
            const Point_lanes from{x, safe_div(y - cosine * x, sine)};
            const float4 rounded = metal::select(metal::max(a.level + first, b.level + second), from.length() - round, x > cosine * y && y > cosine * x);
            return metal::select(plain, rounded, cornered);
        };
        const float4 phase = math_tau * unit_draws(cell_word(shape.keys, 3));
        const float4 wander = metal::cos(phase) * variation[0].value + metal::sin(phase) * variation[1].value;
        return (count == 2U ? rectangle() : polygon()) + wander;
    }

    [[gnu::always_inline]] auto resolved(const Impression& hit, const Dual<2> trim, const Unit_pair& pair) const -> Unit_pair {
        const Cell_part part = part_at(hit.index, hit.first);
        const Place place = place_unit(part, {hit.middle, hit.half_extent, {}}, hit.moved, trim);
        const uint key = named(place.name);
        const Projection view = projected(drawing(key), place.middle, units.gaps());
        const auto corner_point = [&](const uint index) { return float3(departed(corner(part, index) + hit.moved), units.cell.corners[part.first + index].bulge); };
        return contact(pair, key, place, view, Closed_outline::traced(Steps<material_cell_corners>(place.corners), corner_point, view.local.point.xy + place.middle));
    }

    [[gnu::always_inline]] auto repeated(const Dual<2> trim) const -> Unit_pair {
        struct Course {
            Nearest nearest;
            Cell_part part;
            uint bounded = 0U;
            float4 box = float4(INFINITY, INFINITY, -INFINITY, -INFINITY);
            Repeating_unit unit = {};
            uint line = 0U;
            Row row = {};
            uint column = 0U;
            uint side = 0U;
            Impressions shape = {};
            Outline_lanes contour = {};
        };

        constexpr uint lanes = 4U;
        const auto advanced = [&](const uint, const Course& held) __attribute__((always_inline)) {
            const Cell_part part = held.part;
            const auto measured = [&] {
                const float4 box = bounds(part, held.bounded, held.box);
                const uint next = held.bounded + 1U;
                return with<&Course::bounded, &Course::box, &Course::unit>(held, next, box, next == part.count ? enclosed(part, box) : Repeating_unit{});
            };
            const auto entered = [&] {
                const uint next = part.index + 1U;
                const bool more = next < material_cell_units && part.end() < material_cell_corners;
                return Course{held.nearest, more ? part_at(next, part.end()) : Cell_part{.index = material_cell_units}};
            };
            const auto laid = [&] { return with<&Course::line, &Course::row, &Course::column>(held, held.line + 1U, course(part, held.unit, held.line), 0U); };
            const auto traced = [&](const Course& current) __attribute__((always_inline)) {
                const uint4 columns = current.column + uint4(0U, 1U, 2U, 3U);
                const Point_lanes moved = Point_lanes::along(part.step[0], float4(int4(columns) + current.row.first)) + current.row.from;
                const bool start = current.side == 0U;
                const Impressions shape = start ? impressions(part, current.unit, moved) : current.shape;
                const auto outlined = [&] {
                    const auto vertices = [&](const uint index) {
                        const Point_lanes points = moved + corner(part, index);
                        const auto scattered = [&] {
                            const uint4 keys = cell_keys(points, 0U, 1U);
                            const auto shift = [&](const int axis) { return units.scatter[axis] * grid.pitch[axis] * (2.0F * unit_draws(cell_word(keys, axis)) - 1.0F); };
                            return points + Point_lanes{shift(0), shift(1)};
                        };
                        return metal::any(units.scatter > 0.0F) ? scattered() : points;
                    };
                    const uint from = start ? part.count - 1U : current.side - 1U;
                    const Outline_lanes contour = start ? Outline_lanes{{}, {}, vertices(from), bool4(false)} : current.contour;
                    const Point_lanes point = shape.local + shape.center;
                    const auto added = [&](const Outline_lanes& prior, const uint start_index, const uint end_index)
                                           __attribute__((always_inline)) { return prior.extended(vertices(end_index), point, units.cell.corners[part.first + start_index].bulge, end_index); };
                    const Outline_lanes first = added(contour, from, current.side);
                    const Outline_lanes second = added(first, current.side, current.side + 1U);
                    return current.side + 3U == part.count ? added(second, current.side + 1U, current.side + 2U) : second;
                };
                const Outline_lanes contour = part.count > 2U ? outlined() : Outline_lanes{};
                const auto competed = [&] {
                    const float4 levels = metal::max(distances(shape, contour, part.count), trim.value);
                    const float4 valid = metal::select(float4(FLT_MAX), levels, columns < current.row.count);
                    const int closest = highest_lane(-valid);
                    const float4 remaining = metal::select(valid, float4(FLT_MAX), columns == columns[closest]);
                    const int other = highest_lane(-remaining);
                    const auto hit = [&](const int index) { return Impression{valid[index], part.index, part.first, current.unit.middle, current.unit.half_extent, moved.lane(index)}; };
                    const Nearest first = current.nearest.met(hit(closest));
                    const Nearest next = remaining[other] < FLT_MAX ? first.met(hit(other)) : first;
                    return with<&Course::nearest, &Course::column, &Course::side>(current, next, current.column + lanes, 0U);
                };
                return current.side + 3U >= part.count ? competed() : with<&Course::shape, &Course::contour, &Course::side>(current, shape, contour, current.side + 2U);
            };
            const auto crossed = [&] {
                const Course current = held.column < held.row.count ? held : laid();
                return current.column < current.row.count ? traced(current) : current;
            };
            return held.bounded < part.count ? measured() : held.column < held.row.count || held.line < held.unit.rows.count ? crossed() : entered();
        };
        constexpr uint pairs = (material_cell_corners / 2U) * material_unit_window * ((material_unit_window + lanes - 1U) / lanes);
        const Nearest found =
            fold(Steps<material_cell_units + material_cell_corners + pairs>(), Course{{}, part_at(0U, 0U)}, advanced, [](const Course& held) { return held.part.index < material_cell_units; }).nearest;
        const auto ranked = [&](const Unit_pair held, const Impression hit) { return hit.distance < held.second.distance ? resolved(hit, trim, held) : held; };
        return ranked(ranked(ranked({}, found.first), found.second), found.third);
    }

    auto openness(const float2 setback) const -> float {
        struct Area {
            float solid;
            uint first;
        };

        const auto added = [&](const uint index, const Area held) {
            const Cell_part part = part_at(index, held.first);
            const float repeat = metal::abs(wedge(part.step[0], part.step[1]));
            const auto body = [&] {
                const float2 axis = corner(part, 1U) - corner(part, 0U);
                const auto area = [&] {
                    const metal::float2x2 stock = rotation(safe_normalize(axis));
                    const auto edge = [&](const uint to, const float accumulated) {
                        const uint from = to > 0U ? to - 1U : part.count - 1U;
                        const float2 first = corner(part, from);
                        const float2 last = corner(part, to);
                        const float2 side = last - first;
                        const float span = metal::length(side);
                        const float bulge = units.cell.corners[part.first + from].bulge;
                        const float turn = 4.0F * metal::atan(bulge);
                        const auto curved = [&] {
                            const float radius = 0.25F * span * (1.0F + bulge * bulge) / metal::abs(bulge);
                            return float2(0.5F * radius * radius * (turn - metal::sin(turn)), radius * metal::abs(turn) / span);
                        };
                        const float2 arc = metal::abs(bulge) > 0.002F && span > 0.0F ? curved() : float2(span * span * bulge / 3.0F, 1.0F);
                        const float2 normal(-side.y, side.x);
                        const float loss = metal::length(normal * units.joint) + metal::dot(metal::abs(normal * stock), setback);
                        return accumulated + 0.5F * wedge(first, last) + arc.x - 0.5F * arc.y * loss;
                    };
                    return fold(Steps<material_cell_corners>(part.count), 0.0F, edge);
                };
                const float2 span = metal::abs(axis);
                const float2 size = metal::max(span - units.joint - (span.x >= span.y ? setback : setback.yx), 0.0F);
                return part.count == 2U ? size.x * size.y : area();
            };
            const float area = part.count > 1U && repeat > 0.0F ? metal::max(body(), 0.0F) / repeat : 0.0F;
            return Area{held.solid + area, part.end()};
        };
        return metal::saturate(1.0F - fold(Steps<material_cell_units>(), Area{}, added, [](const Area held) { return held.first < material_cell_corners; }).solid);
    }

    // --- [ASHLAR]

    struct Block {
        int4 name;
        float4 box;
        bool whole;
    };

    auto block(const uint index) const -> Block {
        const float2 module = grid.pitch;
        const int2 cell = int2(metal::floor(at.point.xy / module)) + int2(int(index % 3U), int(index / 3U)) - 1;
        const int odd = (cell.x + cell.y) & 1;
        const auto crossing = [&](const int x, const int y) { return departed(float2(cell + int2(x, y)) * module); };
        return {int4(grid.address(float2(cell) * module), 0, 0), float4(crossing(0, 1 - odd).x, crossing(odd, 0).y, crossing(1, odd).x, crossing(1 - odd, 1).y), true};
    }

    auto halved(const Block whole, const uint path) const -> Block {
        return fold(Steps<material_ashlar_divisions>(units.divisions), whole, [&](const uint level, const Block parent) {
            const uint node = (1U << level) + (path & ((1U << level) - 1U));
            const bool beyond = ((path >> level) & 1U) != 0U;
            const float2 size = parent.box.zw - parent.box.xy;
            const float2 draw = draws(int4(whole.name.xy, int(node), 2)).xy;
            const bool2 across(size.x >= size.y, size.x < size.y);
            const bool split = draw.x < 1.0F - safe_div(metal::min(size.x, size.y), metal::max(size.x, size.y));
            const float2 cut = parent.box.xy + size * (0.5F + 0.5F * units.scatter * (2.0F * draw.y - 1.0F));
            const float4 half_box = beyond ? float4(metal::select(parent.box.xy, cut, across), parent.box.zw) : float4(parent.box.xy, metal::select(parent.box.zw, cut, across));
            return split ? Block{parent.name, half_box, parent.whole} : Block{parent.name, parent.box, parent.whole && !beyond};
        });
    }

    template <typename Consider>
    [[gnu::always_inline]] auto ashlar(const Consider consider) const -> Unit_pair {
        constexpr uint leaves = 1U << uint(material_ashlar_divisions);
        return fold(Steps<9U>(), Unit_pair{}, [&](const uint index, const Unit_pair before) {
            const Block whole = block(index);
            const auto leaf = [&](const uint path, const Unit_pair held) {
                const Block part = halved(whole, path);
                const int4 name(part.name.xy, int(path), 3);
                return part.whole ? consider(held, Place::boxed(name, 0U, part.box.xy, part.box.zw)) : held;
            };
            return near(0.5F * (whole.box.xy + whole.box.zw), 0.5F * (whole.box.zw - whole.box.xy)) ? fold(Steps<leaves>(1U << Steps<material_ashlar_divisions>(units.divisions).count), before, leaf)
                                                                                                    : before;
        });
    }

    // --- [FAN]

    struct Fan {
        float2 pitch;
        float radius;
        Run lines;
    };

    auto fanned() const -> Fan {
        const float2 pitch = grid.pitch * float2(1.0F, 0.5F);
        const float radius = metal::max(0.5F * pitch.x, pitch.y);
        return {pitch, radius, Run::within((at.point.y + float2(-radius - margin, radius + margin)) / pitch.y)};
    }

    [[gnu::always_inline]] auto sett(const Fan fan, const uint visit) const -> Place {
        const float2 pitch = fan.pitch;
        const float radius = fan.radius;
        const float ring = 2.0F * radius / float(metal::max(units.divisions, 1U));
        const float2 place = at.point.xy;
        const auto center = [&](const int line, const int column) { return float2(float(column) + 0.5F * float(line & 1), float(line)) * pitch; };
        const auto nearest_column = [&](const int line) { return int(metal::rint(place.x / pitch.x - 0.5F * float(line & 1))); };
        const auto rimmed = [&](const int line, const float sign) {
            const float2 spoke = place - center(line, nearest_column(line));
            const float distance = metal::max(metal::length(spoke), FLT_MIN);
            const float2 outward = sign * spoke / distance;
            const Outline_side boundary{distance, sign * (distance - radius), outward, sign / distance};
            return boundary.measured(at) + 0.5F * length(varying_direction(outward, boundary.turning(at)) * units.joint);
        };
        const int line = fan.lines.first + int(visit / 4U);
        const int column = nearest_column(line);
        const float2 tip = center(line, column) + float2(0.0F, radius);
        const float2 spoke = place - tip;
        const float distance = metal::length(spoke) / ring;
        const float turn = metal::fract(metal::precise::atan2(spoke.y, spoke.x) / math_tau);
        const int level = int(distance) + int(visit / 2U % 2U) * (metal::fract(distance) < 0.5F ? -1 : 1);
        const int count = int(metal::rint(math_tau * (float(metal::max(level, 0)) + 0.5F)));
        const int2 scale = grid.address(center(line, column));
        const float along = metal::fract(turn - draws(int4(scale, level, 4)).x) * float(count);
        const int index = int(metal::floor(along)) + int(visit % 2U) * (metal::fract(along) < 0.5F ? -1 : 1);
        const float2 radial = bearing(math_tau * (turn + (float(index) + 0.5F - along) / float(count)));
        const float inner = float(level) * ring;
        const Dual<2> cover = max(rimmed(line, 1.0F), max(rimmed(line + 1, -1.0F), rimmed(line + 2, -1.0F)));
        return level >= 0 ? Place::wedge_shaped(int4(scale, level, 5 + (index + count) % count), 0U, tip + radial * (inner + 0.5F * ring), radial, inner, ring, M_PI_F / float(count), false, cover)
                          : Place{};
    }

    template <typename Consider>
    [[gnu::always_inline]] auto setts(const Consider consider) const -> Unit_pair {
        const Fan fan = fanned();
        return fold(Steps<4U * material_unit_window>(4U * fan.lines.count), Unit_pair{}, [&](const uint visit, const Unit_pair held) {
            const Place place = sett(fan, visit);
            return place.corners > 0U ? consider(held, place) : held;
        });
    }

    // --- [ARCHES]

    auto arched(const Surface_location wall) const -> Arch_ring {
        const material_arch arch = units.arch;
        const float half_span = 0.5F * arch.span;
        const float rise = metal::min(arch.rise, half_span);
        const float radius = 0.5F * (rise + half_span * (half_span / rise));
        const float spring = radius - rise;
        const float width = arch.ring > 0.0F ? arch.ring : grid.pitch.x;
        const float2 relative = wall.point.xy - arch.spring - float2(0.0F, 0.5F * (rise + width - arch.jamb));
        const float2 fits(arch.span + 2.0F * width, rise + width + arch.jamb);
        const float2 period = metal::select(float2(0.0F), grid.tile.period, grid.tile.period >= fits);
        const float2 crown = arch.spring + period * metal::rint(safe_div(relative, period)) + float2(0.0F, rise);
        return {wall.shifted(float3(-crown, 0.0F)), crown, radius, width, metal::precise::atan2(half_span, spring), rise, half_span, arch.jamb};
    }

    [[gnu::always_inline]] auto voussoirs(const Arch_ring ring, const Unit_pair start) const -> Unit_pair {
        const float middle_radius = ring.radius + 0.5F * ring.width;
        const float sweep = 2.0F * ring.half_sweep;
        const uint pairs = Steps<material_arch_units / 2U>(metal::rint((sweep * middle_radius / grid.pitch.y - 1.0F) * 0.5F)).count;
        const uint count = units.arch.voussoirs > 0U ? metal::min(units.arch.voussoirs, uint(material_arch_units)) : 2U * pairs + 1U;
        const float step = sweep / float(count);
        const float offset = metal::precise::atan2(-ring.at.point.x, ring.at.point.y + ring.radius);
        const float across = metal::clamp((offset + ring.half_sweep) / step, 0.0F, float(count - 1U));
        const float angular = metal::min(metal::precise::atan2(margin, ring.radius) / step + 1.0F, 0.5F * float(material_unit_window - 1));
        const Run nearby = Run::within(metal::clamp(metal::floor(across) + float2(-angular, angular), 0.0F, float(count - 1U)));
        const auto addressable = [&](const uint visit, const Unit_pair held) {
            const int index = nearby.first + int(visit);
            const float yaw = (float(index) + 0.5F) * step - ring.half_sweep;
            const float2 heading = bearing(yaw);
            const float2 radial = safe_normalize(grid.tile.stated * float2(-heading.y, heading.x));
            const int4 from_crown(2 * index + 1 - int(count), 0, 0, -1);
            return met(held, Place::wedge_shaped(from_crown, units.arch.kind, grid.tile.stated * ring.point(yaw, 0.5F * ring.width), radial, ring.radius, ring.width, 0.5F * step, true));
        };
        return fold(Steps<material_unit_window>(nearby.count), start, addressable);
    }

    // --- [SEARCH]

    [[gnu::always_inline]] auto nearest(const Dual<2> trim) const -> Unit_pair {
        const auto consider = [&](const Unit_pair held, const Place candidate) { return met(held, with<&Place::cover>(candidate, max(trim, candidate.cover))); };
        switch (units.tessellation) {
        case material_tessellation_cell:
            return repeated(trim);
        case material_tessellation_ashlar:
            return ashlar(consider);
        case material_tessellation_fan:
            return setts(consider);
        }
        return {};
    }
};

// --- [SURFACE_SAMPLING]

inline auto material_units::pitch() const -> float2 {
    const auto brick = [&] { return metal::max(size + gaps(), finest_relief); };
    const float2 asked = metal::max(size + joint, finest_relief);
    const float ratio = tessellation == material_tessellation_cell ? cell.ratio : 0.0F;
    const float height = ratio > 0.0F ? metal::max(asked.y, asked.x / ratio) : asked.y;
    return bonded() ? brick() : float2(ratio > 0.0F ? ratio * height : asked.x, height);
}

inline auto material_units::steps() const -> Pattern_steps {
    const Unit_module loose{.pitch = pitch()};
    const float2 block = loose.pitch * (tessellation == material_tessellation_ashlar ? 2.0F : 1.0F);
    const bool celled = tessellation == material_tessellation_cell;
    const auto courses = [&]() -> Pattern_steps {
        const float2 repeats = bond.module(sides(), joint, {}).repeats(FLT_MAX);
        return {float2(repeats.x, 0.0F), float2(0.0F, repeats.y), angle};
    };
    return bonded() ? courses() : Pattern_steps{celled ? loose.place(float4(cell.along)) : float2(block.x, 0.0F), celled ? loose.place(float4(cell.up)) : float2(0.0F, block.y), angle};
}

inline auto material_units::spacings() const -> metal::array<Pattern_steps, material_stated_steps_limit> {
    struct Stated {
        metal::array<Pattern_steps, material_stated_steps_limit> patterns;
        uint count;
        float4 along;
    };

    const Unit_module loose{.pitch = pitch()};
    const Pattern_steps whole = steps();
    const auto added = [&](const uint index, Stated held) {
        const float4 along(float2(cell.parts[index].pitch), 0.0F, 0.0F);
        const auto beside = [&] {
            held.patterns[held.count] = {loose.place(along), float2(0.0F, whole.up.y), angle};
            return Stated{held.patterns, held.count + 1U, along};
        };
        return cell.parts[index].sides > 1U && metal::any(along > 0.0F) && metal::any(along != held.along) ? beside() : held;
    };
    const uint parts = tessellation == material_tessellation_cell && !bonded() ? uint(material_cell_units) : 0U;
    const auto laid = [&] {
        return fold(Steps<material_cell_units>(parts), Stated{{{whole}}, 1U, float4(cell.along)}, added, [](const Stated held) { return held.count < material_stated_steps_limit; }).patterns;
    };
    return metal::all(size > 0.0F) ? laid() : metal::array<Pattern_steps, material_stated_steps_limit>{};
}

[[gnu::always_inline]] inline auto material_units::module(const Pattern_period period) const -> Unit_module {
    const float2 taken = pitch();
    const metal::float2x2 still(1.0F);
    const bool upright = bonded() && angle == 0.0F;
    const Bond_module set = bonded() ? bond.module(sides(), joint, upright ? period : Pattern_period()) : Bond_module{};
    const float2 closed = metal::select(float2(0.0F), period.length, set.closed > 0.0F);
    const Repeating_lattice tile = upright ? Repeating_lattice{.stated = still, .laid = still, .period = closed} : repeating(steps(), period);
    const auto along_course = [&](const float2 side) {
        const float2 own = tile.stated * (side * tile.period);
        return metal::abs(own.y) <= 0x1p-12F * metal::abs(own.x) ? metal::abs(own.x) : 0.0F;
    };
    const float length = metal::max(along_course(float2(1.0F, 0.0F)), along_course(float2(0.0F, 1.0F)));
    return {taken, bonded() ? float2(0.0F) : taken - metal::max(size + joint, finest_relief), set, {float2(length), period.stretch}, tile};
}

// --- [WALLS]

inline auto material_units::owner(const uint object) const -> material_unit_object {
    const uint row = objects.count > 1U ? row_named<&material_unit_object::object>(objects, object) : 0U;
    return row < objects.count ? objects.first[row] : material_unit_object{};
}

inline auto material_units::start(const material_unit_object wall) const -> float2 {
    const bool2 centered(wall.along == material_landing_middle, wall.up == material_landing_middle);
    return origin + float3(wall.origin).xy - 0.5F * pitch() * float2(centered && !bonded());
}

[[gnu::always_inline]] inline auto material_units::set_out(const material_unit_object wall, const Bond_module module) const -> Set_out_wall {
    const bool upright = angle == 0.0F;
    const bool3 sawn(wall.along != material_landing_ends, wall.up != material_landing_ends, false);
    const bool3 ended = float3(wall.high) > float3(wall.low) && bool3(upright, upright, true);
    const float3 first(start(wall), wall.origin.z);
    const float3 room(margin, margin, 0.0F);
    const float3 low = metal::select(float3(-INFINITY, -INFINITY, 0.0F), float3(wall.low) - first + room, ended);
    const float3 high = metal::select(float3(INFINITY), float3(wall.high) - first - room, ended);
    const Unit_box rows{metal::select(low, float3(-INFINITY), sawn), metal::select(high, float3(INFINITY), sawn)};
    const auto landed = [&] {
        const Unit_place unit = module.at(float3(0.0F, 0.0F, low.z), rows);
        const float3 middle = 0.5F * (float3(unit.whole.low) + float3(unit.whole.high));
        const bool3 centered(wall.along == material_landing_middle, wall.up == material_landing_middle, false);
        return metal::select(float3(0.0F), metal::select(float3(unit.nominal.low), middle, centered), sawn);
    };
    const float3 shift = metal::any(sawn) ? landed() : float3(0.0F);
    return {wall.choices, module, {low + shift, high + shift}, rows, float3(0.0F, 0.0F, wall.origin.z) - shift};
}

inline auto Set_out_wall::at(const float3 place) const -> Unit_place {
    const Unit_place found = module.at(metal::clamp(place - line, float3(edges.low), float3(edges.high)), rows);
    const auto moved = [&](const Unit_box box) { return Unit_box{float3(box.low) + line, float3(box.high) + line}; };
    const auto sawn = [&](const Unit_box box) { return moved(Unit_box{metal::max(float3(box.low), float3(edges.low)), metal::min(float3(box.high), float3(edges.high))}); };
    return with<&Unit_place::whole, &Unit_place::piece, &Unit_place::nominal>(found, moved(found.whole), sawn(found.piece), sawn(found.nominal));
}

inline auto material_units::batch(const material_lot_rows from, const uint element, const uint object, const float2 place, const float2 period) const -> Unit_draw {
    constexpr uint choosing = 7U;
    constexpr float fewest = 3.0F;
    const float2 middle = (place + 0.5F) * pitch() + 0.5F * float2(gathering.pack);
    const uint taken = metal::min(uint(unit_draws(element, choosing).x * float(gathering.open)), metal::max(gathering.open, 1U) - 1U);
    const bool gathered = metal::all(period == 0.0F || period >= fewest * float2(gathering.pack));
    const auto packed = [&](const uint stream, const float alike) {
        return correlated_draw(unit_draws(element, stream).x, middle, float2(gathering.pack), gathered ? metal::sqrt(alike) : 0.0F, period, branch(branch(seed ^ object, stream), taken), 1.0F);
    };
    const uint found = row_drawn<&material_lot::share, &material_lot::name>(from, [&](const uint name) { return packed(name, from.first[row_named<&material_lot::name>(from, name)].gathered); });
    return {element, found < from.count ? from.first[found].name : 0U, packed(0U, gathering.likeness)};
}

[[gnu::always_inline]] inline auto material_units::drawn(const Unit_place unit, const material_unit_choice_rows choices, const uint object, const uint instance, const float2 period) const
    -> Unit_draw {
    const auto stated = [](const device int32_t* const place) { return int3(place[0], place[1], place[2]); };
    const auto other = [&](const uint index) { return metal::any(stated(choices.first[index].address) != int3(unit.address)); };
    const uint row = fold(Steps<field_rows_limit>(choices.count), 0U, [](const uint, const uint held) { return held + 1U; }, other);
    const material_unit_choice choice = row < choices.count ? choices.first[row] : material_unit_choice{};
    const int3 place = row < choices.count ? int3(choice.drawn[0], choice.drawn[1], choice.drawn[2]) : int3(unit.address);
    const uint drawer = row < choices.count ? named(choice.object, instance) : object;
    const material_lot_rows own = row_at(bond.kinds, unit.kind).lots;
    const Unit_draw found = batch(own.count > 0U ? own : lots, metal::max(hashed(int4(place, as_type<int>(drawer)), seed).x, 1U), drawer, float2(place.xy), period);
    return choice.lot != 0U ? with<&Unit_draw::lot>(found, choice.lot) : found;
}

// --- [STAGES]

[[gnu::always_inline]] static inline auto recessed(const Surface_state unit) -> Surface_state {
    const float depth = metal::max(unit.gap_depth, 0.0F);
    return unit.raised(unit_coverage(-unit.edge).without_unresolved_variance() * -depth).with<&Surface_state::gap_depth>(-metal::abs(unit.gap_depth));
}

[[gnu::always_inline]] static inline auto faced(const Surface_state unit) -> Surface_state {
    const float depth = metal::max(-unit.gap_depth, 0.0F);
    return unit.raised(unit_coverage(-unit.edge).without_unresolved_variance() * depth).with<&Surface_state::gap_depth>(metal::abs(unit.gap_depth));
}

[[gnu::always_inline]] static inline auto pierced(const Surface_state unit, const float solid = 1.0F) -> Surface_state {
    return unit.with<&Surface_state::surface>(with<&metal_surface_properties::opacity>(unit.surface, unit.surface.opacity * shape_coverage(-unit.unit.opening).value * solid));
}

[[gnu::always_inline]] static inline auto site_in_view(const Surface_state held) -> Surface_location {
    const Dual<2> worn = held.surroundings.worn;
    return worn.value > 0.0F ? sunk(held.site, worn) : held.site;
}

[[gnu::always_inline]] static inline auto from_corner(const Surface_state held) -> Surface_location {
    const float2 half_extent = float3(held.unit.half_extent).xy;
    const Surface_location at = held.unit.within * wall_axes;
    return present(half_extent) ? at.shifted(float3(half_extent, 0.0F)) : held.site;
}

template <typename Distort>
[[gnu::always_inline]] inline auto material_units::laid(const Surface_state held, const Distort distorted) const -> Surface_state {
    struct Arch_cut {
        Arch_ring ring;
        Dual<2> aperture = INFINITY;
        Dual<2> trim = -INFINITY;
        bool voussoirs{};
    };

    const auto undivided = [&] {
        const Surface_unit whole{.own = {held.element, held.element, held.part, 0U}, .within = held.stock * wall_axes, .period = held.period.length};
        return present(float3(held.unit.half_extent).xy) ? held : held.with<&Surface_state::unit>(whole);
    };
    const auto divided = [&] {
        const material_unit_object belongings = owner(held.object.object);
        const Unit_module grid = module(held.period);
        const Surface_location face = site_in_view(held) * wall_axes;
        const float2 first = start(belongings);
        const Surface_location still{face.point - float3(first, 0.0F), face.dx, face.dy, face.outward};
        const Surface_location wall = swayed(tolerance, grid.tile.period, seed, still);
        const Surface_location at = turned_by(grid.tile.stated, wall);
        const float margin = widest() + metal::max(grid.spare.x, grid.spare.y) + farthest_deviation * (metal::length(tolerance.shift) + metal::length(tolerance.size) + tolerance.wander)
                             + metal::min(metal::max(at.span().x, at.span().y), bonded() ? metal::min(grid.pitch.x, grid.pitch.y) : metal::max(grid.pitch.x, grid.pitch.y));
        const uint object = named(held.object.object, held.object.instance);
        const Unit_layout<Distort> layout{*this, grid, at, margin, distorted, outline_variation(tolerance, grid.tile.period, wall, branch(seed, 3U)), object, held.object.instance, first};

        const bool arched = arch.span > 0.0F && arch.rise > 0.0F;
        const auto cut_through = [&] {
            const Arch_ring ring = layout.arched(wall);
            const Dual<2> radial = ring.distance();
            const Dual<2> aperture = ring.aperture(radial);
            const Dual<2> band = ring.band(radial);
            const Dual<2> trim = -min(band, aperture);
            const Dual<2> clip = trim + 0.5F * length(border_normal(at, trim) * gaps());
            return Arch_cut{ring, aperture, clip, band.value < margin};
        };
        const Arch_cut opening = arched ? cut_through() : Arch_cut{};
        const auto fenced = [&] {
            const auto beyond = [&](const float2 axis, const float2 limits) {
                const Dual<2> along = plane_axis(still, axis) + metal::dot(first, axis);
                return limits.y > limits.x ? max(along - limits.y, limits.x - along) : Dual<2>(-INFINITY);
            };
            return max(beyond(float2(1.0F, 0.0F), float2(belongings.low.x, belongings.high.x)), beyond(float2(0.0F, 1.0F), float2(belongings.low.y, belongings.high.y)));
        };
        const material_set_corner_rows edges = belongings.edges;
        const auto outlined = [&] {
            const auto corner = [&](const uint index) { return float3(float2(edges.first[index].place) - first, edges.first[index].bulge); };
            const auto ring = [&](const uint index) { return uint(edges.first[index].ring); };
            return Closed_outline::traced(Steps<field_rows_limit>(edges.count), corner, ring, still.point.xy).distance(still);
        };
        const Dual<2> outside = edges.count > 0U ? outlined() : Dual<2>(-INFINITY);
        const Dual<2> trim = max(max(opening.trim, outside), bonded() && angle == 0.0F ? Dual<2>(-INFINITY) : fenced());
        const auto searched = [&] { return bonded() ? layout.bonded(set_out(belongings, grid.bond), trim) : typename Unit_layout<Distort>::Laid_bond{layout.nearest(trim)}; };
        const auto courses = trim.value < margin ? searched() : typename Unit_layout<Distort>::Laid_bond{};
        const Unit_pair pair = opening.voussoirs ? layout.voussoirs(opening.ring, courses.pair) : courses.pair;
        const Unit unit = pair.first.distance < FLT_MAX ? layout.finished(pair.first) : Unit{.laid = {.within = at, .period = grid.tile.period}, .edge = margin, .stock = at * wall_axes, .open = 1.0F};
        const bool joined = pair.second.distance < FLT_MAX;
        const Unit neighbor = joined ? layout.finished(pair.second) : unit;
        const float2 footprints = unit.laid.within.span().xy * 0.5F / float3(unit.laid.half_extent).xy;
        const float seen = pair.first.distance < FLT_MAX ? frequency_clamp(metal::max(footprints.x, footprints.y)) : 1.0F;
        const auto merged = [&] {
            const float open = tessellation == material_tessellation_cell && !arched && !bonded() ? layout.openness(unit.setback) : unit.open;
            const Dual<2> mean = -sqrt(unit.edge.slope_energy().without_unresolved_variance()) * metal::sin(metal::asin(1.0F - 2.0F * open) / 3.0F);
            return mix(mean, unit.edge, seen) + hidden(unit.edge, 1.0F, seen);
        };
        const Dual<2> outline = seen < 1.0F ? merged() : unit.edge;
        const Dual<2> beside = max(unit.edge, 0.0F);
        const Dual<2> gap = joined ? beside + max(neighbor.edge, 0.0F) : Dual<2>();
        const Dual<2> toward = gap.value > 0.0F ? min(beside / gap, 0.5F) : Dual<2>();
        const Dual<2> rise = joined ? mix(unit.face, neighbor.face, toward) : unit.face;
        const Surface_unit own = with<&Surface_unit::opening>(unit.laid, min(min(opening.aperture, -outside), courses.opening));
        const Surface_unit beside_own = with<&Surface_unit::neighbor, &Surface_unit::neighbor_center, &Surface_unit::neighbor_half_extent, &Surface_unit::neighbor_along>(
            own, neighbor.laid.own, neighbor.laid.center, neighbor.laid.half_extent, neighbor.laid.along);
        const material_joint_width parting = row_at(bond.joints, pair.first.side);
        const auto chips = with<&material_chipping::share>(edge.chips, metal::min(edge.chips.share / metal::max(pair.first.distortion.soundness, FLT_MIN), 0.9F));
        const Chipped chip = chips.lost(pair.first.corner.distance(), unit_coverage(outline), unit.stock, own.own.element);
        return broken_off(held.with<&Surface_state::stock,
                                  &Surface_state::period,
                                  &Surface_state::edge,
                                  &Surface_state::bed,
                                  &Surface_state::gap,
                                  &Surface_state::gap_depth,
                                  &Surface_state::element,
                                  &Surface_state::part,
                                  &Surface_state::lot,
                                  &Surface_state::wear,
                                  &Surface_state::corner,
                                  &Surface_state::unit>(unit.stock,
                                  Pattern_period(float2(0.0F), held.period.stretch),
                                  outline,
                                  held.height + rise,
                                  gap,
                                  parting.depth > 0.0F ? parting.depth : depth,
                                  own.own.element,
                                  layout.numbered(own.own.kind),
                                  own.own.lot,
                                  0.0F,
                                  with<&Surface_corner::visibility>(pair.first.corner, seen),
                                  joined ? beside_own : own)
                              .raised(rise + edge.fall(outline)),
            chip);
    };
    return metal::all(size > 0.0F) ? divided() : undivided();
}

[[gnu::always_inline]] inline auto material_units::operator()(const Surface_state held) const -> Surface_state { return pierced(recessed(laid(held))); }

#endif
