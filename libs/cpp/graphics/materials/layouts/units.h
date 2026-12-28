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

enum { material_unit_window = 16 };

// --- [TYPES] ---------------------------------------------------------------------------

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

typedef struct SUBJECT(variation) material_gathering {
    packed_float2 pack PARAMETER(parameter_unit_meter,
        0.0F,
        100.0F,
        "Length along a course and height of courses that one pack lasts for, or all the open ones together, 0 where units were mixed one by one. A tile that holds fewer than three mixes them too")
        USUAL(0.0F, 3.0F);
    float likeness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Correlation of the units of one pack in their place in the batch, as in one part of a kiln");
    uint32_t open PARAMETER(parameter_unit_one, 0, 64, "Packs a layer takes units from at once, each unit from any of them, 0 for one after another. They run out together") USUAL(1, 6);
} material_gathering;

typedef struct ROLE(finish, 1.0F) SUBJECT(pattern) material_units {
    simd_float2 size PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length and height of a unit, which the bond counts, 0 for one undivided piece");
    simd_float2 joint PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Width of the gap between units beside each other and between units above each other, where a joint of the bond states none")
        USUAL(0.0F, 0.02F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth of that gap where nothing fills it. A gap deeper than the breadth of its units runs through the wall, and nothing fills it")
        USUAL(0.002F, 0.05F);
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the pattern counterclockwise on its wall, an arch in it staying upright");
    float breadth PARAMETER(parameter_unit_meter,
        0.0F,
        100.0F,
        "Depth of a unit into its wall, 0 for half its length less a joint, as a header needs. Gaps as deep as a breadth stated here leave air behind the unit, so a hole goes through it");
    material_bond bond MEANING("Courses, leaves, drawings or outlines the units are laid in, none for one undivided piece");
    material_zone_rows zones MEANING("Arches, medallions and openings laid into the pattern, which come round with it on a tile that holds them whole");

    material_tolerance tolerance;
    material_edge_section edge;
    material_crown crown MEANING("Shape of a face between its edges");
    simd_float2 lap PARAMETER(parameter_unit_radian, -0.5F, 0.5F, "Slope every unit leans at, its right end and its foot standing out over the next");
    simd_float2 origin PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Place of the first unit, to the right and up");
    packed_float3 cut PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Size of the raw block units are cut from, 0 leaving each where it lies");
    uint32_t turns PARAMETER(parameter_unit_one, 0, 4, "Ways a unit fits its place, each as likely");
    material_lot_rows lots MEANING("Lots the units come from, for every kind that names none of its own");
    material_gathering gathering MEANING("Packs the units came in, which the lots follow as far as each states");
    float margin PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Room a bond leaves at the edges of its wall, apart from its joints") USUAL(0.0F, 0.01F);
    material_unit_object_rows objects SUPPLIED("What belongs to each object a bond lies on");
    uint32_t seed SEED("Draw of the units");
#ifdef __METAL_VERSION__
    template <typename Distort = struct Unit_distortion>
    auto laid(const Surface_state held, const Distort distorted = {}) const -> Surface_state;

    auto coursed() const -> bool { return bond.divisions.count > 0U; }

    auto divided() const -> bool { return metal::all(size > 0.0F) && (coursed() || bond.tiling.outlines.count > 0U); }

    auto gaps() const -> float2 { return coursed() ? float2(bond.between(1U, joint).width) : joint; }

    auto pitch() const -> float2 { return metal::max(size + gaps(), finest_relief); }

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

    auto quoin(const struct Unit_place unit, const material_unit_object wall) const -> uint;

    [[gnu::always_inline]] auto drawn(const struct Unit_place unit, const material_unit_object wall, const uint object, const uint instance, const float2 period) const -> struct Unit_draw;

    auto steps() const -> Pattern_steps;

    auto spacings() const -> metal::array<Pattern_steps, 1> { return {{divided() ? steps() : Pattern_steps{}}}; }

    auto module(const Pattern_period period) const -> struct Unit_module;

    auto zone(const uint index, const material_unit_object wall, const float2 from, const float2 near, const struct Unit_module grid) const -> material_zone;
#endif
    STAGE
} material_units;

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float3 wall_axes(1.0F, -1.0F, 1.0F);

// --- [TYPES] ---------------------------------------------------------------------------

struct Unit_module {
    float2 pitch;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OUTLINES]

inline auto Surface_corner::rounded(const float mean) const -> Surface_corner { return with<&Surface_corner::radius>(*this, metal::max(radius, metal::min(draw * mean, limit))); }

inline auto Surface_corner::distance() const -> Dual<2> { return Outline_corner{across.field(), along.field(), tangent.field()}.rounded(radius); }

// --- [FACE_PROFILES]

static inline auto unit_coverage(const Dual<2> edge, const float blend = 0.0F) -> Dual<2> { return shape_coverage(edge, metal::sqrt(blend * blend + metal::max(edge.slope_variance(), 0.0F))); }

[[gnu::always_inline]] static inline auto broken_off(const Surface_state held, const Chipped chip) -> Surface_state { return chip.marked(held).raised(-chip.loss); }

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

struct Unit_wedge {
    float2 middle;
    float2 half_box;
    float2 axis;
    float2 half_extent MEANING("Half its length and height, its joints among them");
    metal::array<float3, 4> corners;
    uint count;

    static auto of(const float2 center, const float2 radial, const float inner, const float width, const float half_angle, const bool upright) -> Unit_wedge {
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
            center,
            metal::abs(radial) * extent.x + metal::abs(tangent) * extent.y,
            upright ? radial : tangent,
            upright ? extent : extent.yx,
            {{float3(far - outside, bulge), float3(far + outside, 0.0F), float3(near + inside, inner > 0.0F ? -bulge : 0.0F), float3(near - inside, 0.0F)}},
            inner > 0.0F ? 4U : 3U
        };
    }
};

template <typename Distort>
struct Unit_layout {
private:
    struct Unit_outline {
        Surface_corner corner;
        bool sawn MEANING("The nearest side was cut");
        uint side MEANING("Joint it meets its neighbor across") = 0U;
    };

    struct Unit_contact {
        float distance = FLT_MAX;
        Surface_corner corner;
        float2 direction MEANING("Way the wander of the layout moves its outline");
        Unit_frame frame MEANING("On the face in view");
        Unit_frame laid MEANING("On the face of the wall");
        Unit_identity own;
        Unit_distortion distortion;
        float rise;
        float depth = INFINITY;
        float behind = 0.0F MEANING("Depth of what a cut left of it behind the face in view");
        float3 sides = 0.0F MEANING("Length, height and depth it was made with, 0 for an outline, whose face is its laid one");
        float course MEANING("Height from its bed to the bed above");
        float turn = 0.0F;
        float mirrored = 1.0F;
        int3 address;
        uint quarters = 0U;
        uint side = 0U;
        uint sawn = 0U;
        uint turned = 0U MEANING("End of its course where it belongs to the wall that meets this one, 1 the first and 2 the last");
        bool quoin = false MEANING("Laid at a corner, where both walls find it in its own frame alone");
    };

    struct Unit_pair {
        Unit_contact first;
        Unit_contact second;

        [[gnu::always_inline]] auto met(const Unit_contact next) const -> Unit_pair {
            return next.distance < first.distance ? Unit_pair{next, first} : next.distance < second.distance ? Unit_pair{first, next} : *this;
        }
    };

public:
    const material_units& units;
    Unit_module grid;
    material_unit_object wall;
    Surface_location solid MEANING("Place in the frame the pattern is stated in, with its depth");
    int2 lanes MEANING("Axes of the face in view: along and up on the face of the wall, through and up on a return, along and through on its top");
    Surface_location at MEANING("Place on that face");
    float margin;
    Distort distorted;
    Dual_vector<2, 2> variation;
    uint object MEANING("Number its draws take in, of the object and the instance");
    uint instance;
    float2 start;

    struct Projection {
        Unit_pose pose;
        Surface_location local;
    };

    struct Laid_units {
        Unit_pair pair;
        Dual<2> opening = INFINITY;
        Dual<2> trim MEANING("What cuts the units laid around it") = -INFINITY;
    };

    // --- [UNITS]

    [[gnu::always_inline]] static auto unit_corner(const Outline_corner corner, const uint2 words, const float2 half_extent) -> Surface_corner {
        const float draw = -metal::log(unit_draws(pcg(uint3(words, corner.index))).x);
        return {corner.across, corner.along, corner.tangent, draw, metal::min(half_extent.x, half_extent.y) * float(corner.tangent.value > 0.0F), 0.0F, 1.0F};
    }

    template <typename Inset>
    static auto unit_box(const Surface_location at, const float2 half_extent, const Inset inset, const uint2 words) -> Surface_corner {
        const bool2 beyond = at.point.xy >= 0.0F;
        const float2 side = metal::select(float2(-1.0F), float2(1.0F), beyond);
        const float2 across(side.x, 0.0F);
        const float2 up(0.0F, side.y);
        const Dual<2> x = plane_axis(at, across) + (inset(varying_direction(across, 0.0F)) - half_extent.x);
        const Dual<2> y = plane_axis(at, up) + (inset(varying_direction(up, 0.0F)) - half_extent.y);
        return unit_corner({max(x, y), x.value >= y.value ? y : x, 1.0F, uint(beyond.x) + 2U * uint(beyond.y)}, words, half_extent);
    }

    static auto outline_variation(const material_tolerance tolerance, const float2 period, const Surface_location at, const uint seed) -> Dual_vector<2, 2> {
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

    auto centered(const float2 middle) const -> float3 { return float3(start + grid.tile.laid * grid.tile.homed(middle), 0.0F); }

    auto near(const float2 middle, const float2 half_box) const -> bool { return metal::all(metal::abs(at.point.xy - middle) <= half_box + margin); }

    static auto spanned(const metal::float2x2 frame, const float2 size) -> float2 { return metal::max(metal::abs(frame[0]) * size.x + metal::abs(frame[1]) * size.y, finest_relief); }

    static auto parted(const float2 axis, const float2 joint) -> float2 { return float2(metal::length(axis * joint), metal::length(float2(-axis.y, axis.x) * joint)); }

    [[gnu::always_inline]] auto projected(const uint element, const Unit_frame frame, const Surface_location place) const -> Projection {
        const Unit_pose pose = units.tolerance.posed(cell_words(element), 0.5F * frame.joint);
        return {pose, turned_by(metal::transpose(pose.turned), place.shifted(float3(-frame.middle, 0.0F)).shifted(float3(-pose.shift, 0.0F)))};
    }

    template <typename Outlined>
    [[gnu::always_inline]] auto contact(const Unit_place unit, const Unit_frame frame, const Dual<2> trim, const Outlined outlined) const -> Unit_contact {
        const Unit_draw drawn = units.drawn(unit, wall, object, instance, grid.tile.period);
        const uint place = metal::max(hashed(int4(int3(unit.address), 0), units.seed).x, 1U);
        const Unit_identity own{drawn.element, place, frame.kind, drawn.lot, drawn.standing};
        const Projection view = projected(own.element, frame, at);
        const Unit_distortion distortion = distorted(own, centered(frame.middle), grid.tile.period);
        const metal::float2x2 axes = rotation(frame.axis);
        const float2 setback = 2.0F * frame.half_extent * distortion.strain;
        const auto fired = [&](const Dual_vector<2, 2> normal) {
            const Dual<2> shrinkage = abs(dot(normal, axes[0])) * setback.x + abs(dot(normal, axes[1])) * setback.y;
            return 0.5F * shrinkage - abs(normal[0]) * view.pose.growth.x - abs(normal[1]) * view.pose.growth.y;
        };
        const Unit_outline outline = outlined(view, fired);
        const Surface_corner corner = outline.corner.rounded(units.edge.corner);
        const float2 direction = outline.sawn ? float2(0.0F) : bearing(math_tau * unit_draws(view.pose.words).w);
        const float distance = corner.distance().value + metal::dot(variation.value(), direction);
        const bool clipped = trim.value >= distance;
        return {
            .distance = metal::max(trim.value, distance),
            .corner = clipped ? Surface_corner{.across = trim} : corner,
            .direction = clipped ? float2(0.0F) : direction,
            .frame = frame,
            .laid = frame,
            .own = own,
            .distortion = distortion,
            .rise = unit.projection,
            .depth = units.breadth > 0.0F ? units.breadth : INFINITY,
            .course = grid.pitch.y,
            .address = int3(unit.address),
            .quarters = unit.quarters,
            .side = outline.side,
            .sawn = uint(clipped || outline.sawn),
            .quoin = units.quoin(unit, wall) != 0U
        };
    }

    template <typename Corner>
    [[gnu::always_inline]] auto contact(const Unit_place unit, const Unit_frame frame, const Dual<2> trim, const uint count, const Corner corner) const -> Unit_contact {
        return contact(unit, frame, trim, [&](const Projection view, const auto fired) __attribute__((always_inline)) {
            const auto inset = [&](const Dual_vector<2, 2> normal) { return 0.5F * length(normal * frame.joint) + fired(normal); };
            const Closed_outline outline = Closed_outline::traced(Steps<field_rows_limit>(count), corner, view.local.point.xy + frame.middle);
            return Unit_outline{unit_corner(outline.corner(view.local, count, inset), view.pose.words.xy, frame.half_extent), false};
        });
    }

    [[gnu::always_inline]] auto contact(const Unit_place unit, const uint kind, const Unit_wedge wedge, const float2 joint, const Dual<2> trim) const -> Unit_contact {
        const float2 half_extent = metal::max(wedge.half_extent - 0.5F * parted(wedge.axis, joint), finest_relief);
        return contact(unit, {wedge.middle, half_extent, wedge.axis, joint, kind}, trim, wedge.count, [&](const uint index) { return wedge.corners[index]; });
    }

    MEANING("Place in the frame of a quoin brick the other wall lays, whose end shows here") static auto turned_in(const Unit_contact found, const Surface_location square, const float2 half_extent)
        -> Surface_location {
        const float side = found.turned == 2U ? -1.0F : 1.0F;
        const metal::float3x3 around(float3(0.0F, 0.0F, -side), float3(0.0F, 1.0F, 0.0F), float3(side, 0.0F, 0.0F));
        return (around * square).shifted(float3(0.5F * side * found.sides.x, 0.0F, -half_extent.x));
    }

    [[gnu::always_inline]] auto finished(const Unit_contact found) const -> Unit {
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
        const float2 setback = 2.0F * half_extent * found.distortion.strain;
        const float2 shut = 2.0F * found.frame.half_extent;
        const float2 taken = metal::saturate((shut - shut * found.distortion.strain) / (shut + parted(found.frame.axis, found.frame.joint)));
        const float2 growth(metal::dot(metal::abs(axes[0]), pose.growth), metal::dot(metal::abs(axes[1]), pose.growth));
        const float2 solid_extent = metal::max(half_extent - 0.5F * setback + growth, finest_relief);
        const float2 bow = 0.5F * found.distortion.curvature * solid_extent * solid_extent;
        const auto crowned = [&] {
            const material_crown warp{.rise = bow, .fullness = 2.0F, .share = 1.0F, .rolls = 1U};
            return (units.crown.rolls > 0U ? units.crown.raised(square, half_extent) : Dual<2>()) + warp.raised(square, half_extent);
        };
        const float2 span = square.span().xy * 0.5F / metal::max(half_extent, finest_relief);
        const float visible = frequency_clamp(metal::max(span.x, span.y));
        const float along = spanned(axes, half_extent).x;
        const Dual<2> arris = arris_fall(found.turn, plane_axis(local, float2(1.0F, 0.0F)), along);
        const Dual<2> leaned = plane_axis(local, units.lap * float2(1.0F, -1.0F) + pose.lean) + pose.proud - arris;
        const bool fronted = lanes.x == 0 && lanes.y == 1;
        const Dual<2> face = fronted ? leaned * visible + hidden(leaned, 1.0F, visible) + found.rise : Dual<2>();
        const float3 whole(2.0F * half_extent, found.depth);
        const uint facing = side_in_view(metal::abs(square.normal()));
        const float2 shown = facing == 0U ? whole.xy : facing == 1U ? whole.zy : whole.xz;
        const auto cut_open = [&] {
            const auto inward = [&](const float2 axis) { return 0.5F * metal::dot(whole.xy, axis) - abs(plane_axis(square, axis)); };
            const Dual<2> back = abs(square.along(float3(0.0F, 0.0F, 1.0F))) + (fronted ? found.behind : 0.0F);
            return max(min(min(inward(float2(1.0F, 0.0F)), inward(float2(0.0F, 1.0F))), min(back, whole.z - back)), 0.0F);
        };
        const bool opened = found.behind > finest_relief;
        return {
            Surface_unit{
                .own = found.own,
                .within = within,
                .half_extent = found.turned != 0U ? 0.5F * float3(found.sides.x, 2.0F * solid_extent.y, 2.0F * solid_extent.x) : float3(spanned(turn, solid_extent), 0.5F * found.depth),
                .center = centered(found.laid.middle),
                .along = float3(safe_normalize(grid.tile.laid * (pose.turned * unseated[0])), 0.0F),
                .period = grid.tile.period,
                .address = found.address,
                .course = grid.tile.laid * float2(0.0F, found.course),
                .projection = found.rise,
                .mirrored = found.mirrored,
                .sawn = found.sawn,
                .face = found.turn != 0.0F && facing == 0U                                     ? uint(!on_laid_side(found.turn, local.point.x, along))
                        : metal::all(found.sides > 0.0F) && metal::all(metal::isfinite(shown)) ? side_made(found.sides, shown)
                                                                                               : facing,
                .joint = row_at(units.bond.joints, found.side).name,
                .broken = opened ? Dual<2>(1.0F) : Dual<2>(),
                .break_depth = opened ? cut_open() : Dual<2>()
            },
            found.corner.distance() + dot(variation, found.direction),
            face + (fronted && (units.crown.rolls > 0U || metal::any(bow != 0.0F)) ? crowned() : Dual<2>()),
            seat.shifted((pose.slab - 0.5F) * float3(units.cut)),
            1.0F - taken.x * taken.y
        };
    }

    // --- [COURSES]

    [[gnu::always_inline]] auto clay(const Set_out_wall set, const Unit_place unit, const Dual<2> trim) const -> Unit_contact {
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
        const Unit_frame laid = framed(low.xy, high.xy, gaps.xy);
        const float2 half_box = 0.5F * (seen(high) - seen(low));
        const float4 piece(seen(piece_low) - frame.middle, seen(piece_high) - frame.middle);
        const bool4 sawn(piece.xy > -half_box, piece.zw < half_box);
        const uint2 before(unit.low_joints[lanes.x], unit.low_joints[lanes.y]);
        const uint2 after(unit.high_joints[lanes.x], unit.high_joints[lanes.y]);
        const bool turned = units.angle != 0.0F && metal::any(grid.tile.period > 0.0F);
        const Unit_place home = turned ? with<&Unit_place::address>(unit, set.at(float3(grid.tile.homed(laid.middle), 0.0F)).address) : unit;
        const auto boxed = [&](const Projection view, const auto fired) __attribute__((always_inline)) {
            const float2 left = 0.5F * (piece.zw - piece.xy);
            const Surface_location inside = view.local.shifted(float3(-0.5F * (piece.xy + piece.zw), 0.0F));
            const auto cut = [&](const float2 side) { return metal::any(metal::select(sawn.xy, sawn.zw, side > 0.0F) && side != 0.0F); };
            const auto inset = [&](const Dual_vector<2, 2> normal) { return cut(normal.value()) ? dot(normal, view.pose.shift) : fired(normal); };
            const float2 past = metal::abs(inside.point.xy) - left;
            const int nearest = past.x >= past.y ? 0 : 1;
            const bool later = inside.point[nearest] >= 0.0F;
            return Unit_outline{unit_box(inside, left, inset, view.pose.words.xy), (later ? sawn.zw : sawn.xy)[nearest], later ? after[nearest] : before[nearest]};
        };
        const int through = 3 - lanes.x - lanes.y;
        const float middle = 0.5F * (low[through] + high[through]);
        const bool farther = through != 2 && solid.point[through] > middle;
        const float behind = farther ? high[through] - piece_high[through] : piece_low[through] - low[through];
        return with<&Unit_contact::laid, &Unit_contact::depth, &Unit_contact::behind, &Unit_contact::sides, &Unit_contact::course, &Unit_contact::turn, &Unit_contact::turned>(
            contact(home, frame, trim, boxed), laid, high.z - low.z, behind, units.sides(unit.size), high.y - low.y + 2.0F * (unit.nominal.high[1] - unit.piece.high[1]), kind.turn, unit.turned);
    }

    [[gnu::always_inline]] auto courses(const Set_out_wall set, const Dual<2> trim) const -> Laid_units {
        const auto seen = [&](const float3 held) { return float2(held[lanes.x], held[lanes.y]); };
        const auto met = [&](const Laid_units held, const Unit_place unit) __attribute__((always_inline)) {
            const auto opened = [&] {
                const float2 low = seen(2.0F * float3(unit.nominal.low) - float3(unit.piece.low));
                const float2 high = seen(2.0F * float3(unit.nominal.high) - float3(unit.piece.high));
                const auto beyond = [&](const float2 axis) { return abs(plane_axis(at, axis) - 0.5F * metal::dot(low + high, axis)) - 0.5F * metal::dot(high - low, axis); };
                return with<&Laid_units::opening>(held, min(held.opening, max(beyond(float2(1.0F, 0.0F)), beyond(float2(0.0F, 1.0F)))));
            };
            switch (row_at(units.bond.kinds, unit.kind).vacancy) {
            case material_vacancy_none:
                return with<&Laid_units::pair>(held, held.pair.met(clay(set, unit, trim)));
            case material_vacancy_joint:
                return held;
            case material_vacancy_open:
                return opened();
            }
        };
        const auto window = [&](const float side) {
            float3 place = lanes.x == 0 && lanes.y == 1 ? float3(0.0F) : solid.point;
            place[lanes.x] = at.point.x + side * margin;
            place[lanes.y] = at.point.y + side * margin;
            return place;
        };
        return set.swept(window(-1.0F), window(1.0F), lanes, Laid_units{}, met);
    }

    // --- [OUTLINES]

    auto departed(const float2 place) const -> float2 {
        const float2 most = float2(units.bond.tiling.scatter) * grid.pitch;
        const auto moved = [&] { return place + most * (2.0F * unit_draws(int4(grid.address(place), 0, 1), units.seed ^ object).xy - 1.0F); };
        return metal::any(most > 0.0F) ? moved() : place;
    }

    struct Outline_copy {
        Tile_outline outline;
        Pattern_copy copy;
        metal::float2x2 stated;
        uint index;
        float2 middle MEANING("Of its box, and half that box, both as the outline is stated");
        float2 half_box;
        float2 slipped;

        [[gnu::always_inline]] auto place(const float2 own) const -> float2 { return stated * copy.placed(own) + slipped; }

        [[gnu::always_inline]] auto corner(const uint at) const -> float3 {
            const float3 own = copy.outlined(outline.count(), [&](const uint next) { return outline.corner(next); })(at);
            return float3(stated * own.xy + slipped, own.z);
        }

        [[gnu::always_inline]] auto axis() const -> float2 {
            const auto side = [&](const uint next) { return place(outline.corner(next + 1U).xy) - place(outline.corner(next).xy); };
            const float2 first = side(0U);
            const float2 second = side(1U);
            return safe_normalize(outline.squared() && metal::length_squared(second) > metal::length_squared(first) ? second : first);
        }

        auto unit(const uint sett) const -> Unit_place { return {.address = int3(copy.step, int((copy.turn * 64U + index) * (1U << 14U) + sett)), .key = 0U, .kind = outline.row.kind, .inside = 0U}; }
    };

    template <typename State, typename Visit>
    [[gnu::always_inline]] auto outlines(const float2 place, const float reach, const State start_state, const Visit visit) const -> State {
        const material_tiling tiling = units.bond.tiling;
        return fold(Steps<field_rows_limit>(tiling.outlines.count), start_state, [&](const uint index, const State held) __attribute__((always_inline)) {
            const Tile_outline outline{tiling.outlines.first[index], grid.pitch};
            const float4 box = outline.box();
            const float2 middle = 0.5F * (box.xy + box.zw);
            const float2 half_box = 0.5F * (box.zw - box.xy) + float2(tiling.scatter) * grid.pitch;
            const float2 most = tiling.stray * grid.pitch.x * safe_normalize(outline.place(float4(tiling.along)));
            const auto visited = [&](const State before, const Pattern_copy copy) __attribute__((always_inline)) {
                const float2 slipped = tiling.stray > 0.0F ? most * (2.0F * unit_draws(int4(copy.step.y, 0, 0, 6), units.seed ^ object).x - 1.0F) : float2(0.0F);
                return visit(before, Outline_copy{outline, copy, grid.tile.stated, index, middle, half_box, slipped});
            };
            return grid.pattern.copies(grid.pattern.figure(middle, half_box + metal::abs(most)), place, reach, held, visited);
        });
    }

    [[gnu::always_inline]] auto fitted(const Outline_copy laid) const -> Unit_frame {
        const float2 axis = laid.axis();
        const float2 half_extent = spanned(metal::transpose(rotation(axis)), spanned(laid.stated * laid.copy.axes, laid.half_box)) - 0.5F * parted(axis, units.joint);
        return {laid.place(laid.middle), metal::max(half_extent, finest_relief), axis, units.joint, row_at(units.bond.kinds, laid.outline.row.kind).name};
    }

    struct Sett_ring {
        float2 foot;
        float width;
        float inner;
        float from MEANING("Turn its first sett starts at");
        int count;

        auto sett(const int index) const -> Unit_wedge {
            const float2 radial = bearing(math_tau * (from + (float(index) + 0.5F) / float(count)));
            return Unit_wedge::of(foot + radial * (inner + 0.5F * width), radial, inner, width, M_PI_F / float(count), false);
        }
    };

    auto ring(const Outline_copy laid, const uint level) const -> Sett_ring {
        const float width = laid.outline.row.ring * grid.pitch.x;
        const float from = unit_draws(int4(int3(laid.unit(level << 8U).address), 4), units.seed ^ object).x;
        return {laid.place(laid.outline.place(float4(laid.outline.row.foot))), width, float(level) * width, from, int(metal::rint(math_tau * (float(level) + 0.5F)))};
    }

    auto sett(const Outline_copy laid, const uint level, const int index, const int count) const -> Unit_place { return laid.unit((level << 8U) + 1U + uint((index + count) % count)); }

    [[gnu::always_inline]] auto rounds(const Unit_pair before, const Outline_copy laid, const Unit_frame frame, const Dual<2> trim) const -> Unit_pair {
        const float2 spoke = at.point.xy - laid.place(laid.outline.place(float4(laid.outline.row.foot)));
        const float distance = metal::length(spoke) / (laid.outline.row.ring * grid.pitch.x);
        const float turn = metal::precise::atan2(spoke.y, spoke.x) / math_tau;
        const Dual<2> rim = Closed_outline::traced(Steps<field_rows_limit>(laid.outline.count()), [&](const uint index) { return laid.corner(index); }, at.point.xy).distance(at);
        const Dual<2> cover = max(trim, rim + 0.5F * length(border_normal(at, rim) * units.joint));
        const auto met = [&](const uint visit, const Unit_pair held) __attribute__((always_inline)) {
            const int level = int(distance) + int(visit / 2U) * (metal::fract(distance) < 0.5F ? -1 : 1);
            const Sett_ring own = ring(laid, uint(metal::max(level, 0)));
            const float along = metal::fract(turn - own.from) * float(own.count);
            const int index = int(metal::floor(along)) + int(visit % 2U) * (metal::fract(along) < 0.5F ? -1 : 1);
            return level >= 0 ? held.met(contact(sett(laid, uint(level), index, own.count), frame.kind, own.sett(index), units.joint, cover)) : held;
        };
        return cover.value < margin ? fold(Steps<4U>(), before, met) : before;
    }

    [[gnu::always_inline]] auto tiled(const Dual<2> trim) const -> Laid_units {
        const auto met = [&](const Laid_units held, const Outline_copy laid) __attribute__((always_inline)) {
            const Unit_frame frame = fitted(laid);
            const material_unit_kind kind = row_at(units.bond.kinds, laid.outline.row.kind);
            const auto corner = [&](const uint index) {
                const float3 own = laid.corner(index);
                return float3(departed(own.xy), own.z);
            };
            const auto whole = [&] {
                const Unit_place unit = with<&Unit_place::projection>(laid.unit(0U), kind.projection);
                return held.pair.met(with<&Unit_contact::mirrored>(contact(unit, frame, trim, laid.outline.count(), corner), laid.copy.mirrored));
            };
            const auto opened = [&] {
                const Dual<2> rim = Closed_outline::traced(Steps<field_rows_limit>(laid.outline.count()), corner, at.point.xy).distance(at);
                return min(held.opening, rim - 0.5F * length(border_normal(at, rim) * units.joint));
            };
            switch (kind.vacancy) {
            case material_vacancy_none:
                return with<&Laid_units::pair>(held, laid.outline.row.ring > 0.0F ? rounds(held.pair, laid, frame, trim) : whole());
            case material_vacancy_joint:
                return held;
            case material_vacancy_open:
                return with<&Laid_units::opening>(held, opened());
            }
        };
        return outlines(grid.tile.laid * at.point.xy, margin, Laid_units{}, met);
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

    // --- [ZONES]

    struct Laid_zone {
        Zone_rings rings;
        uint index;

        auto address(const uint ring, const uint voussoir, const uint count) const -> int3 { return int3(2 * int(voussoir) + 1 - int(count), int(index * 64U + ring), material_leaf_voussoir); }

        [[gnu::always_inline]] auto voussoir(const uint ring, const uint voussoir, const uint count, const metal::float2x2 stated) const -> Unit_wedge {
            const float2 along = rings.length * float2(float(voussoir), float(voussoir + 1U)) / float(count);
            const Curve_station from = rings.zone.station(along.x);
            const Curve_station to = rings.zone.station(along.y);
            const auto raised = [&](const Curve_station station, const uint built, const float at) { return stated * (station.place + station.outward * rings.built(built, at)); };
            const float2 inner[2] = {raised(from, ring, along.x), raised(to, ring, along.y)};
            const float2 outer[2] = {raised(from, ring + 1U, along.x), raised(to, ring + 1U, along.y)};
            const float turned = metal::precise::atan2(wedge(from.outward, to.outward), metal::dot(from.outward, to.outward));
            const float bulge = metal::tan(0.25F * turned);
            const float2 radial = safe_normalize(stated * (from.outward + to.outward));
            const float2 chords(metal::distance(inner[0], inner[1]), metal::distance(outer[0], outer[1]));
            const float2 across = 0.5F * (outer[0] + outer[1] - inner[0] - inner[1]);
            const float2 extent(0.5F * (metal::length(across) + metal::abs(bulge) * chords.x), 0.5F * metal::max(chords.x, chords.y));
            return {
                0.25F * (inner[0] + inner[1] + outer[0] + outer[1]),
                metal::abs(radial) * extent.x + metal::abs(radial.yx) * extent.y + metal::abs(bulge) * chords.y,
                radial,
                extent,
                {{float3(inner[0], bulge), float3(inner[1], 0.0F), float3(outer[1], -bulge), float3(outer[0], 0.0F)}},
                4U
            };
        }
    };

    [[gnu::always_inline]] auto zoned(const Surface_location place) const -> Laid_units {
        const auto met = [&](const uint index, const Laid_units held) __attribute__((always_inline)) {
            const material_zone zone = units.zone(index, wall, start, place.point.xy, grid);
            const Zone_cut cut = zone.cut(place, grid.pitch);
            const Curve_place found = cut.at;
            const Laid_zone laid{cut.rings, index};
            const Dual<2> inside = min(cut.band, cut.aperture);
            const Dual<2> trim = -inside + 0.5F * length(border_normal(place, inside) * units.gaps());
            const auto ringed = [&](const uint ring, const Unit_pair before) __attribute__((always_inline)) {
                const uint count = laid.rings.voussoirs(ring, found.turned);
                const float step = found.length / float(count);
                const float2 joint(units.bond.between(zone.rings.first[ring].joint, units.joint).width);
                const int reach = int(metal::min(metal::ceil(margin / step) + 1.0F, 0.5F * float(material_unit_window) - 1.0F));
                const int nearest = int(metal::clamp(metal::floor(found.along.value / step), 0.0F, float(count - 1U)));
                return fold(Steps<material_unit_window>(uint(2 * reach + 1)), before, [&](const uint visit, const Unit_pair last) __attribute__((always_inline)) {
                    const int next = nearest + int(visit) - reach;
                    const uint at_index = uint(zone.closed != 0U ? wrapped_index(next, int(count)) : metal::clamp(next, 0, int(count) - 1));
                    const Unit_wedge wedge = laid.voussoir(ring, at_index, count, grid.tile.stated);
                    const Unit_place unit{.address = laid.address(ring, at_index, count)};
                    const bool once = zone.closed != 0U ? 2 * reach < int(count) || visit < count : next == int(at_index);
                    return once && near(wedge.middle, wedge.half_box) ? last.met(contact(unit, zone.rings.first[ring].kind, wedge, joint, -INFINITY)) : last;
                });
            };
            const Unit_pair pair = cut.band.value < margin ? fold(Steps<field_rows_limit>(zone.rings.count), held.pair, ringed) : held.pair;
            return Laid_units{pair, min(held.opening, cut.aperture), max(held.trim, trim)};
        };
        return fold(Steps<field_rows_limit>(units.zones.count + wall.zones.count), Laid_units{}, met);
    }
};

// --- [SURFACE_SAMPLING]

inline auto material_units::steps() const -> Pattern_steps {
    const auto lifted = [&]() -> Pattern_steps {
        const float2 repeats = bond.module(sides(), joint, {}).repeats(FLT_MAX);
        return {float2(repeats.x, 0.0F), float2(0.0F, repeats.y), angle};
    };
    const Tile_outline scale{{}, pitch()};
    return coursed() ? lifted() : Pattern_steps{scale.place(float4(bond.tiling.along)), scale.place(float4(bond.tiling.up)), angle};
}

[[gnu::always_inline]] inline auto material_units::module(const Pattern_period period) const -> Unit_module {
    const metal::float2x2 still(1.0F);
    const bool upright = coursed() && angle == 0.0F;
    const Bond_module set = coursed() ? bond.module(sides(), joint, upright ? period : Pattern_period()) : Bond_module{};
    const auto patterned = [&] {
        const Pattern_steps repeat = steps();
        return repeating(bond.tiling.symmetry, metal::float2x2(float2(repeat.along), float2(repeat.up)), period, angle);
    };
    const Repeating_pattern pattern = coursed() ? Repeating_pattern{} : patterned();
    const auto closed = [&]() -> Repeating_lattice { return {.stated = still, .laid = still, .period = metal::select(float2(0.0F), period.length, set.closed > 0.0F)}; };
    return {pitch(), set, pattern, upright ? closed() : coursed() ? repeating(steps(), period) : pattern.lattice};
}

// --- [WALLS]

inline auto material_units::owner(const uint object) const -> material_unit_object {
    const uint row = objects.count > 1U ? row_named<&material_unit_object::object>(objects, object) : 0U;
    return row < objects.count ? objects.first[row] : material_unit_object{};
}

inline auto material_units::start(const material_unit_object wall) const -> float2 {
    const bool2 centered(wall.along == material_landing_middle, wall.up == material_landing_middle);
    return origin + float3(wall.origin).xy - 0.5F * pitch() * float2(centered && !coursed());
}

MEANING("Zone of the pattern, or of the wall past those, counted from a place on the wall") inline auto material_units::zone(
    const uint index, const material_unit_object wall, const float2 from, const float2 near, const Unit_module grid) const -> material_zone {
    const bool shared = index < zones.count;
    const float2 shift = shared ? start(wall) - from : -from;
    const material_zone stated = shared ? zones.first[index] : wall.zones.first[index - zones.count];
    const material_zone found = shared ? stated.homed(near - shift, grid.tile.period, grid.pitch) : stated;
    return with<&material_zone::place>(found, metal::packed_float2(float2(found.place) + shift));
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
    const auto cornered = [](const material_wall_end end) { return Bond_corner{end.ending, uint(end.corner != 0U), end.angle > 0.0F ? 1.0F / metal::sin(end.angle) - 1.0F : 0.0F, end.returns != 0U}; };
    const Bond_corners corners{cornered(wall.left), cornered(wall.right), wall.shared};
    const auto landed = [&] {
        const Unit_place unit = module.at(float3(0.0F, 0.0F, low.z), rows, corners);
        const float3 middle = 0.5F * (float3(unit.whole.low) + float3(unit.whole.high));
        const bool3 centered(wall.along == material_landing_middle, wall.up == material_landing_middle, false);
        return metal::select(float3(0.0F), metal::select(float3(unit.nominal.low), middle, centered), sawn);
    };
    const float3 shift = metal::any(sawn) ? landed() : float3(0.0F);
    return {module, {low + shift, high + shift}, rows, corners, float3(0.0F, 0.0F, wall.origin.z) - shift};
}

inline auto Set_out_wall::at(const float3 place) const -> Unit_place {
    const Unit_place found = module.at(metal::clamp(place - line, float3(edges.low), float3(edges.high)), rows, corners);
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

MEANING("Corner a unit stands at, 0 for none") inline auto material_units::quoin(const Unit_place unit, const material_unit_object wall) const -> uint {
    const bool courses = coursed() && unit.address.z >= 0;
    return courses && unit.address.x == 0 ? wall.left.corner : courses && unit.address.x == -1 ? wall.right.corner : 0U;
}

[[gnu::always_inline]] inline auto material_units::drawn(const Unit_place unit, const material_unit_object wall, const uint object, const uint instance, const float2 period) const -> Unit_draw {
    const material_unit_choice_rows choices = wall.choices;
    const auto stated = [](const device int32_t* const place) { return int3(place[0], place[1], place[2]); };
    const auto other = [&](const uint index) { return metal::any(stated(choices.first[index].address) != int3(unit.address)); };
    const uint row = fold(Steps<field_rows_limit>(choices.count), 0U, [](const uint, const uint held) { return held + 1U; }, other);
    const material_unit_choice choice = row < choices.count ? choices.first[row] : material_unit_choice{};
    const uint corner = quoin(unit, wall);
    const int3 own_place = corner != 0U ? int3(-1 - int(corner), unit.address.y, unit.address.z) : int3(unit.address);
    const int3 place = row < choices.count ? int3(choice.drawn[0], choice.drawn[1], choice.drawn[2]) : own_place;
    const uint drawer = row < choices.count ? named(choice.object, instance) : corner != 0U ? 0U : object;
    const material_lot_rows own = row_at(bond.kinds, unit.kind).lots;
    const Unit_draw found = batch(own.count > 0U ? own : lots, metal::max(hashed(int4(place, as_type<int>(drawer)), seed).x, 1U), drawer, float2(place.xy), period);
    return choice.lot != 0U ? with<&Unit_draw::lot>(found, choice.lot) : found;
}

// --- [STAGES]

MEANING("Cuts a gap that waits for it, or takes the cut back") [[gnu::always_inline]] static inline auto gapped(const Surface_state unit, const float cut) -> Surface_state {
    const float depth = metal::max(cut * unit.gap_depth, 0.0F);
    return unit.raised(unit_coverage(-unit.edge).without_unresolved_variance() * (-cut * depth)).with<&Surface_state::gap_depth>(-cut * metal::abs(unit.gap_depth));
}

[[gnu::always_inline]] static inline auto recessed(const Surface_state unit) -> Surface_state { return gapped(unit, 1.0F); }

[[gnu::always_inline]] static inline auto faced(const Surface_state unit) -> Surface_state { return gapped(unit, -1.0F); }

[[gnu::always_inline]] static inline auto pierced(const Surface_state unit, const float solid = 1.0F) -> Surface_state {
    return unit.with<&Surface_state::surface>(with<&metal_surface_properties::opacity>(unit.surface, unit.surface.opacity * shape_coverage(-unit.unit.opening).value * solid));
}

MEANING("Whether the gap beside a unit runs through the wall, so that no mortar holds in it") static inline auto runs_through(const Surface_state held) -> bool {
    return held.unit.opening.value + held.edge.value <= 0.0F;
}

MEANING("Repeat of the wall, which the layout keeps with its units and gives no later step") static inline auto wall_period(const thread Surface_state& held) -> Pattern_period {
    return Pattern_period(float2(held.unit.period), held.period.stretch);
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
    const auto undivided = [&] {
        const Surface_unit whole{.own = {held.element, held.element, held.part, 0U}, .within = held.stock * wall_axes, .period = held.period.length};
        const Unit_identity own = held.unit.own;
        const auto batched = [&] {
            const float2 place = float3(held.unit.center).xy / pitch() - 0.5F;
            const Unit_draw drawn = batch(lots, own.element, named(held.object.object, held.object.instance), place, float2(held.unit.period));
            const Unit_identity taken = with<&Unit_identity::lot, &Unit_identity::standing>(own, drawn.lot, drawn.standing);
            return held.with<&Surface_state::unit, &Surface_state::lot>(with<&Surface_unit::own>(held.unit, taken), drawn.lot);
        };
        const bool stated = own.lot != 0U || own.standing != 0.5F || own.element == 0U;
        return !present(float3(held.unit.half_extent).xy) ? held.with<&Surface_state::unit>(whole) : stated ? held : batched();
    };
    const auto pieced = [&] {
        struct Panel {
            float2 place = 0.0F;
            float turn = 0.0F;
            uint index MEANING("Zone it is, counted from 1, 0 for the wall itself") = 0U;
        };

        const material_unit_object belongings = owner(held.object.object);
        const Unit_module whole = module(held.period);
        const Surface_location face = site_in_view(held) * wall_axes;
        const float2 first = start(belongings);
        const Surface_location still{face.point - float3(first, 0.0F), face.dx, face.dy, face.outward};
        const Surface_location upright = swayed(tolerance, whole.tile.period, seed, still);
        const auto panelled = [&](const uint index, const Panel before) {
            const material_zone found = zone(index, belongings, first, upright.point.xy, whole);
            return found.panel != 0U && found.placed(upright).outward.value < 0.0F ? Panel{found.station(0.0F).place, found.turn, index + 1U} : before;
        };
        const Panel panel = fold(Steps<field_rows_limit>(coursed() ? zones.count + belongings.zones.count : 0U), Panel{}, panelled);
        const metal::float2x2 turned = rotation(panel.turn);
        const Repeating_lattice own_frame{.stated = metal::transpose(turned), .laid = turned, .period = 0.0F};
        const Unit_module fresh = with<&Unit_module::tile, &Unit_module::bond>(whole, own_frame, with<&Bond_module::period, &Bond_module::closed>(whole.bond, float2(0.0F), float2(0.0F)));
        const Unit_module grid = panel.index != 0U ? fresh : whole;
        const Surface_location wall = upright.shifted(float3(-panel.place, 0.0F));
        const auto parted = [&] {
            const auto endless =
                with<&material_unit_object::low, &material_unit_object::high, &material_unit_object::choices>(belongings, packed_float3(0.0F), packed_float3(0.0F), material_unit_choice_rows{});
            return with<&material_unit_object::left, &material_unit_object::right>(endless, material_wall_end{}, material_wall_end{});
        };
        const material_unit_object bounded = panel.index != 0U ? parted() : belongings;
        const Surface_location solid = turned_by(grid.tile.stated, wall);
        const bool deep = coursed() && angle == 0.0F && panel.index == 0U && belongings.high.z > belongings.low.z;
        const uint facing = deep ? side_in_view(metal::abs(solid.normal())) : 0U;
        const int2 lanes = facing == 0U ? int2(0, 1) : facing == 1U ? int2(2, 1) : int2(0, 2);
        const auto seen_on = [&](const float3 held) { return float3(held[lanes.x], held[lanes.y], 0.0F); };
        const Surface_location at = facing == 0U ? solid : Surface_location{seen_on(solid.point), seen_on(solid.dx), seen_on(solid.dy), solid.outward};
        const float margin = widest() + farthest_deviation * (metal::length(tolerance.shift) + metal::length(tolerance.size) + tolerance.wander)
                             + metal::min(metal::max(at.span().x, at.span().y), coursed() ? metal::min(grid.pitch.x, grid.pitch.y) : metal::max(grid.pitch.x, grid.pitch.y));
        const uint whose = named(held.object.object, held.object.instance);
        const uint object = panel.index != 0U ? branch(whose, panel.index) : whose;
        const Unit_layout<Distort> layout{
            *this,
            grid,
            bounded,
            solid,
            lanes,
            at,
            margin,
            distorted,
            Unit_layout<Distort>::outline_variation(tolerance, grid.tile.period, facing == 0U ? wall : at, branch(seed, 3U)),
            object,
            held.object.instance,
            first + panel.place
        };

        const auto arches = facing == 0U ? layout.zoned(wall) : typename Unit_layout<Distort>::Laid_units{};
        const auto fenced = [&] {
            const auto beyond = [&](const float2 axis, const float2 limits) {
                const Dual<2> along = plane_axis(still, axis) + metal::dot(first, axis);
                return limits.y > limits.x ? max(along - limits.y, limits.x - along) : Dual<2>(-INFINITY);
            };
            return max(beyond(float2(1.0F, 0.0F), float2(belongings.low.x, belongings.high.x)), beyond(float2(0.0F, 1.0F), float2(belongings.low.y, belongings.high.y)));
        };
        const material_set_corner_rows edges = belongings.edges;
        const auto outlined = [&] {
            struct Faces {
                uint from;
                Dual<2> walls = INFINITY;
                Dual<2> openings = INFINITY;
            };

            const auto corner = [&](const uint index) { return float3(float2(edges.first[index].place) - first, edges.first[index].bulge); };
            const auto joined = [&](const uint, const Faces before) {
                const auto alike = [&](const uint last) { return last < edges.count && edges.first[last].ring == edges.first[before.from].ring; };
                const uint until = fold(Steps<field_rows_limit>(edges.count - before.from), before.from + 1U, [](const uint, const uint last) { return last + 1U; }, alike);
                const uint count = until - before.from;
                const auto own = [&](const uint index) { return corner(before.from + index % count); };
                const float area = fold(Steps<field_rows_limit>(count), 0.0F, [&](const uint index, const float sum) {
                    return sum + wedge(own(index).xy, own(index + 1U).xy) + own(index).z * metal::distance_squared(own(index).xy, own(index + 1U).xy);
                });
                const Dual<2> line = Closed_outline::traced(Steps<field_rows_limit>(count), own, still.point.xy).distance(still);
                return area > 0.0F ? Faces{until, min(before.walls, line), before.openings} : Faces{until, before.walls, min(before.openings, line)};
            };
            const Faces found = fold(Steps<field_rows_limit>(edges.count), Faces{0U}, joined, [&](const Faces before) { return before.from < edges.count; });
            return max(found.walls.value < INFINITY ? found.walls : Dual<2>(-INFINITY), -found.openings);
        };
        const Dual<2> outside = facing == 0U && edges.count > 0U ? outlined() : Dual<2>(-INFINITY);
        const Dual<2> trim = max(max(arches.trim, outside), coursed() && angle == 0.0F ? Dual<2>(-INFINITY) : fenced());
        const auto searched = [&] { return coursed() ? layout.courses(set_out(bounded, grid.bond), trim) : layout.tiled(trim); };
        const auto found = trim.value < margin ? searched() : typename Unit_layout<Distort>::Laid_units{};
        const auto pair = found.pair.met(arches.pair.first).met(arches.pair.second);
        const Unit unit = pair.first.distance < FLT_MAX ? layout.finished(pair.first) : Unit{.laid = {.within = at, .period = grid.tile.period}, .edge = margin, .stock = at * wall_axes, .open = 1.0F};
        const bool joined = pair.second.distance < FLT_MAX;
        const Unit neighbor = joined ? layout.finished(pair.second) : unit;
        const float3 footprints = unit.laid.within.span() * 0.5F / float3(unit.laid.half_extent);
        const float seen = pair.first.distance < FLT_MAX ? frequency_clamp(metal::max3(footprints.x, footprints.y, footprints.z)) : 1.0F;
        const auto merged = [&] {
            const float open = coursed() || arches.pair.first.distance < FLT_MAX ? unit.open : layout.openness();
            const Dual<2> mean = -sqrt(unit.edge.slope_energy().without_unresolved_variance()) * metal::sin(metal::asin(1.0F - 2.0F * open) / 3.0F);
            return mix(mean, unit.edge, seen) + hidden(unit.edge, 1.0F, seen);
        };
        const Dual<2> outline = seen < 1.0F ? merged() : unit.edge;
        const Dual<2> beside = max(unit.edge, 0.0F);
        const Dual<2> gap = joined ? beside + max(neighbor.edge, 0.0F) : Dual<2>();
        const Dual<2> toward = gap.value > 0.0F ? min(beside / gap, 0.5F) : Dual<2>();
        const Dual<2> rise = joined ? mix(unit.face, neighbor.face, toward) : unit.face;
        const material_joint_width parting = row_at(bond.joints, pair.first.side);
        const float gap_depth = parting.depth > 0.0F ? parting.depth : depth;
        const float thickness = breadth > 0.0F && gap_depth >= breadth ? breadth : held.surface.thickness;
        const Dual<2> beyond = breadth > 0.0F && gap_depth > breadth ? -outline : Dual<2>(INFINITY);
        const Surface_unit own = with<&Surface_unit::opening>(unit.laid, min(min(min(arches.opening, -outside), found.opening), beyond));
        const Surface_unit beside_own = with<&Surface_unit::neighbor, &Surface_unit::neighbor_center, &Surface_unit::neighbor_half_extent, &Surface_unit::neighbor_along>(
            own, neighbor.laid.own, neighbor.laid.center, neighbor.laid.half_extent, neighbor.laid.along);
        const auto chips = with<&material_chipping::share>(edge.chips, metal::min(edge.chips.share / metal::max(pair.first.distortion.soundness, FLT_MIN), 0.9F));
        const Chipped chip = chips.lost(pair.first.corner.distance(), unit_coverage(outline), unit.stock, own.own.element);
        return broken_off(held.with<&Surface_state::surface,
                                  &Surface_state::stock,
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
                                  &Surface_state::unit>(with<&metal_surface_properties::thickness>(held.surface, thickness),
                                  unit.stock,
                                  Pattern_period(float2(0.0F), held.period.stretch),
                                  outline,
                                  held.height + rise,
                                  gap,
                                  gap_depth,
                                  own.own.element,
                                  row_named<&material_unit_kind::name>(bond.kinds, own.own.kind),
                                  own.own.lot,
                                  0.0F,
                                  with<&Surface_corner::visibility>(pair.first.corner, seen),
                                  joined ? beside_own : own)
                              .raised(rise + edge.fall(outline)),
            chip);
    };
    return divided() ? pieced() : undivided();
}

[[gnu::always_inline]] inline auto material_units::operator()(const Surface_state held) const -> Surface_state { return pierced(recessed(laid(held))); }

#endif
