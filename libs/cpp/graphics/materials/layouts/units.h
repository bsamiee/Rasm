#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/relief.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_cell_corners = 32, material_cell_units = 16, material_unit_divisions = 32, material_ashlar_divisions = 4, material_unit_window = 16, material_arch_units = 1023 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_tessellation : uint32_t { material_tessellation_cell, material_tessellation_ashlar, material_tessellation_fan } material_tessellation;

typedef struct material_cell_corner {
    packed_float4 reach PARAMETER(parameter_unit_one, -32.0F, 32.0F, "Place of the corner: lengths and heights of a unit across, then lengths and heights up");
    float bulge PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Bulge of the side that leaves it: tangent of a quarter of its arc, 0 straight");
} material_cell_corner;

typedef struct material_cell_part {
    uint32_t sides PARAMETER(parameter_unit_one, 0, material_cell_corners, "Corners the unit takes in turn, 2 spanning a rectangle and 0 for no unit");
    packed_float2 pitch PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Lengths and heights across after which the unit repeats by itself, as in courses of their own width, 0 to repeat with the cell");
    uint32_t kind PARAMETER(parameter_unit_one, 0, 3, "Kind of unit it is, for stages that treat headers, dots or every other tile differently");
    float rise PARAMETER(parameter_unit_meter, -0.25F, 0.25F, "Face height above the course for a projecting or recessed unit");
} material_cell_part;

typedef struct material_cell {
    material_cell_corner corners MEANING("Corners of each unit in turn, from x toward y")[material_cell_corners];
    material_cell_part parts MEANING("Units of the cell")[material_cell_units];
    packed_float4 along PARAMETER(parameter_unit_one, -32.0F, 32.0F, "First step after which the cell repeats, in the terms of the corners");
    packed_float4 up PARAMETER(parameter_unit_one, -32.0F, 32.0F, "Second step after which the cell repeats");
    float ratio PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Heights a length must span for the pattern to close, joints widening around other units, 0 for any");
} material_cell;

typedef struct material_tolerance {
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

typedef struct material_breaks {
    float share PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of an edge that broke away") USUAL(0.0F, 0.5F);
    float size PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Diameter of the largest break") USUAL(0.004F, 0.04F);
    float slope PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Depth of a break over its radius") USUAL(0.2F, 0.6F);
    float jag PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of a broken face over the depth of its break") USUAL(0.1F, 0.4F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Height each halving keeps on a broken face") USUAL(0.5F, 0.6F);
    uint32_t halvings PARAMETER(parameter_unit_one, 0, 6, "Halvings from the largest break to the smallest, each size taking an equal share");
#ifdef __METAL_VERSION__
    auto lost(const Dual<2> outline, const Dual<2> face, const Surface_location stock, const uint key) const -> struct Unit_damage;
#endif
} material_breaks;

typedef struct material_edge_section {
    material_breaks breaks;
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance from the edge at which the face starts to fall") USUAL(0.0F, 0.01F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Fall of the face at the edge") USUAL(0.0F, 0.01F);
    float fullness PARAMETER(parameter_unit_one, 0.1F, 64.0F, "Exponent of the section: 1 chamfered, 2 eased, more squarer, less coved");
    float corner PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Mean radius of a corner seen from the front, most staying tight and a few lost") USUAL(0.0F, 0.02F);
#ifdef __METAL_VERSION__
    auto fall(const Dual<2> across, const float below) const -> Dual<2>;
#endif
} material_edge_section;

typedef struct material_crown {
    simd_float2 rise PARAMETER(parameter_unit_meter, -0.5F, 0.5F, "Rise of the middle of a unit over its sides, across its length and across its height, a trough below 0") USUAL(0.0F, 0.08F);
    float fullness PARAMETER(parameter_unit_one, 1.0F, 64.0F, "Exponent of that section: 1 a ridge, 2 round, more flatter") USUAL(1.5F, 6.0F);
    float share PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Width of a roll over the distance to the next, less leaving flats between");
    uint32_t rolls PARAMETER(parameter_unit_one, 0, 64, "Rolls side by side across the length of a unit, 0 for a flat face");
#ifdef __METAL_VERSION__
    auto raised(const Surface_location within, const float2 half_extent) const -> Dual<2>;
#endif
} material_crown;

typedef struct material_arch {
    simd_float2 spring PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Midpoint of the springing line in layout coordinates");
    float span PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Clear width between springings, 0 for no arch");
    float rise PARAMETER(parameter_unit_meter, 0.0F, 50.0F, "Rise of the intrados above the springing line, up to half the span");
    float ring PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Radial thickness of the ring, one unit length with its joint at 0");
    float jamb PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Height of the opening below the springing line, 0 for an arch inlaid in its wall");
    uint32_t voussoirs PARAMETER(parameter_unit_one, 0, material_arch_units, "Number of wedges, 0 to derive an odd count from the course height");
    uint32_t kind PARAMETER(parameter_unit_one, 0, 3, "Kind passed to finishes for the bricks of the ring");
} material_arch;

typedef struct ROLE(finish, 1.0F) material_units {
    simd_float2 size PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Length and height of a unit, or of one step in a pattern of many sizes");
    simd_float2 joint PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Width of the gap between units beside each other and between units above each other") USUAL(0.0F, 0.02F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth of that gap where nothing fills it") USUAL(0.002F, 0.05F);
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the whole layout, which then repeats by no tile");
    material_cell cell MEANING("Pattern the units are laid in");
    material_arch arch MEANING("Segmental or semicircular ring cut into the surrounding pattern");
    simd_float2 scatter PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Departure of corners the units share, in lengths and heights, neighbors staying joined");
    float stagger PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Largest departure of a whole straight course along its line, over the length of a unit") USUAL(0.0F, 0.25F);
    material_tessellation tessellation;
    material_tolerance tolerance;
    material_edge_section edge;
    material_crown crown MEANING("Shape of a face between its edges");
    simd_float2 lap PARAMETER(parameter_unit_radian, -0.5F, 0.5F, "Slope every unit leans at, each lying on the next");
    simd_float2 origin PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Place of the first unit");
    packed_float3 cut PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Size of the raw block units are cut from, 0 leaving each where it lies");
    uint32_t turns PARAMETER(parameter_unit_one, 0, 4, "Ways a unit fits its place, each as likely");
    uint32_t divisions PARAMETER(parameter_unit_one, 0, material_unit_divisions, "Halvings of a block of random ashlar, 4 at most, or rings of setts in a fan");
    uint32_t seed MEANING("Draw of the units");
#ifdef __METAL_VERSION__
    auto laid(const Surface_state held) const -> struct Laid_unit;
    template <typename Forming>
    auto laid(const Surface_state held, const Forming forming) const -> struct Laid_unit;

    auto module(const Pattern_period period) const -> struct Unit_module;
#endif
    STAGE
} material_units;

#ifdef __METAL_VERSION__

struct Unit_damage {
    Dual<2> loss;
    Dual<2> wear;
};

struct Unit_side {
    float reach = INFINITY;
    float level = -INFINITY;
    float2 normal = 0.0F;
    float bend = 0.0F;
    float2 nearest = 0.0F;
    bool beyond = false;
    uint index = 0U;

    auto turning(const Surface_location at) const -> Dual<2> {
        const float2 radial = float2(metal::dot(normal, at.dx.xy), metal::dot(normal, at.dy.xy)) * bend;
        const float2 around = float2(wedge(normal, at.dx.xy), wedge(normal, at.dy.xy)) * bend;
        return {0.0F, around, -1.0F * (Dual<2>::outer(around, radial) + Dual<2>::outer(radial, around))};
    }

    auto measured(const Surface_location at) const -> Dual<2> {
        const float2 tangent(-normal.y, normal.x);
        const float2 turn(metal::dot(tangent, at.dx.xy), metal::dot(tangent, at.dy.xy));
        return {level, float2(metal::dot(normal, at.dx.xy), metal::dot(normal, at.dy.xy)), Dual<2>::outer(turn, turn * bend)};
    }
};

struct Unit_contour {
    Unit_side first;
    Unit_side second;
    float3 last;
    bool inside;

    auto extended(const float3 next, const float2 place, const uint index) const -> Unit_contour;

    template <typename Inset>
    auto outline(const Surface_location at, const uint count, const Inset inset, const uint2 words, const float2 half_extent) const -> Surface_corner;
};

struct Unit_points {
    float4 x;
    float4 y;

    auto lane(const int index) const -> float2 { return float2(x[index], y[index]); }

    auto squared() const -> float4 { return x * x + y * y; }

    auto length() const -> float4 { return metal::sqrt(squared()); }

    auto turned() const -> Unit_points { return {y, -x}; }

    auto dot(const Unit_points other) const -> float4 { return x * other.x + y * other.y; }

    auto chosen(const Unit_points other, const bool4 select) const -> Unit_points { return {metal::select(x, other.x, select), metal::select(y, other.y, select)}; }

    static auto along(const float2 axis, const float4 step) -> Unit_points { return {step * axis.x, step * axis.y}; }

    friend auto operator+(const Unit_points a, const Unit_points b) -> Unit_points { return {a.x + b.x, a.y + b.y}; }

    friend auto operator+(const Unit_points a, const float2 b) -> Unit_points { return {a.x + b.x, a.y + b.y}; }

    friend auto operator-(const Unit_points a, const Unit_points b) -> Unit_points { return {a.x - b.x, a.y - b.y}; }

    friend auto operator*(const Unit_points a, const float4 b) -> Unit_points { return {a.x * b, a.y * b}; }
};

struct Unit_sides {
    float4 reach = INFINITY;
    float4 level = -INFINITY;
    Unit_points normal = {};
    uint4 end = 0U;

    auto chosen(const Unit_sides other, const bool4 select) const -> Unit_sides {
        return {metal::select(reach, other.reach, select), metal::select(level, other.level, select), normal.chosen(other.normal, select), metal::select(end, other.end, select)};
    }
};

struct Unit_contours {
    Unit_sides first;
    Unit_sides second;
    Unit_points last;
    bool4 inside;

    [[gnu::always_inline]] auto extended(const Unit_points next, const Unit_points point, const float bulge, const uint index) const -> Unit_contours {
        const Unit_points chord = next - last;
        const Unit_points offset = point - last;
        const float4 span = chord.length();
        const Unit_points heading = chord * safe_div(float4(1.0F), span);
        const Unit_points facing = heading.turned();
        const float4 distance = offset.dot(facing);
        const auto straight = [&] {
            const Unit_points nearest = offset - heading * metal::clamp(offset.dot(heading), float4(0.0F), span);
            return Unit_sides{nearest.squared(), distance, facing, uint4(index)};
        };
        const auto arced = [&] {
            const float sign = metal::copysign(1.0F, bulge);
            const float square = bulge * bulge;
            const float4 radius = span * ((1.0F + square) / (4.0F * metal::abs(bulge)));
            const float4 shift = span * ((1.0F - square) / (4.0F * bulge));
            const Unit_points spoke = offset - chord * 0.5F + facing * shift;
            const float4 radial = metal::max(spoke.length(), FLT_MIN);
            const float4 level = (offset.dot(offset - chord) + 2.0F * shift * distance) / (radial + radius);
            const Unit_points outward = spoke * (sign / radial);
            const bool4 on_arc = outward.dot(facing) * (1.0F + square) >= 1.0F - square;
            const float4 nearest = metal::min(offset.squared(), (point - next).squared());
            return Unit_sides{metal::select(nearest, level * level, on_arc), sign * level, outward, uint4(index)};
        };
        const Unit_sides side = bulge == 0.0F ? straight() : arced();
        const bool4 crossed = ((last.y > point.y) != (next.y > point.y)) && point.x < last.x + safe_div(offset.y * chord.x, chord.y);
        const bool4 beyond = bulge != 0.0F && side.level * bulge < 0.0F && distance * bulge > 0.0F;
        const bool4 nearer = span > 0.0F && side.reach < first.reach;
        const bool4 closer = span > 0.0F && side.reach < second.reach;
        return {first.chosen(side, nearer), second.chosen(side, closer).chosen(first, nearer), next, (inside != crossed) != beyond};
    }
};

struct Unit_module {
    float2 pitch;
    float2 spare;
    float2 stretch;
    float2 period;

    auto place(const float4 reach) const -> float2 { return stretch * float2(metal::dot(reach.xy, pitch), metal::dot(reach.zw, pitch)); }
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
    float2 shrinkage = 0.0F;
    float2 bow = 0.0F;

    auto operator()(const uint, const float2, const float2) const -> Unit_distortion { return *this; }

    auto operator()(const uint4, const Unit_points, const float2) const -> Unit_points { return Unit_points::along(shrinkage, 1.0F); }
};

struct Unit_contact {
    float distance = FLT_MAX;
    Surface_corner corner;
    float2 direction;
    float2 middle;
    float2 half_extent;
    float2 axis;
    float2 sector;
    uint4 words;
    uint part;
    float rise;
    Unit_distortion distortion;
};

struct Unit {
    Dual<2> edge;
    Dual<2> face;
    float2 setback;
    Surface_location within;
    float2 half_extent;
    float open;
    Surface_location stock;
    uint key;
    uint part;
    float2 center;
    float2 solid;
    float2 along;
    float projection;
    bool sawn;

    auto identity() const -> Unit_identity { return {key, key, part, 0U}; }
};

struct Unit_pair {
    Unit_contact first;
    Unit_contact second;

    auto met(const Unit_contact next) const -> Unit_pair { return next.distance < first.distance ? Unit_pair{next, first} : next.distance < second.distance ? Unit_pair{first, next} : *this; }
};

struct Laid_unit {
    Surface_state state;
    Surface_location within;
    float2 half_extent = INFINITY;
    float2 center = 0.0F;
    float2 period = 0.0F;
    Dual<2> opening = INFINITY;
    Dual<2> wear;

    operator Surface_state() const { return state; }

    auto clipped(const Surface_state finished, const float solid = 1.0F) const -> Surface_state {
        return finished.with<&Surface_state::surface>(with<&metal_surface_properties::opacity>(finished.surface, finished.surface.opacity * coverage(-opening).value * solid));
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

static inline auto unit_direction(const float2 normal, const Dual<2> angle) -> Dual_vector<2, 2> {
    return {{{angle.mapped(normal.x, -normal.y, -normal.x), angle.mapped(normal.y, normal.x, -normal.y)}}};
}

static inline auto unit_normal(const Surface_location at, const Dual<2> edge) -> Dual_vector<2, 2> {
    const float2 transverse(-edge.slope.y, edge.slope.x);
    const float2 along = at.dx.xy * transverse.x + at.dy.xy * transverse.y;
    const float scale = safe_div(wedge(at.dx.xy, at.dy.xy), metal::length_squared(along));
    return unit_direction(planar_normal(at, edge), Dual<2>(0.0F, edge.curvature * (transverse * scale)));
}

static inline auto unit_side(const float3 from, const float2 to, const float2 at, const uint index) -> Unit_side {
    const float2 chord = to - from.xy;
    const float2 offset = at - from.xy;
    const float span = metal::length(chord);
    const float2 heading = safe_div(chord, float2(span));
    const float2 facing(heading.y, -heading.x);
    const float bulge = from.z;
    const auto straight = [&] {
        const float2 nearest = offset - heading * metal::clamp(metal::dot(offset, heading), 0.0F, span);
        return Unit_side{metal::length(nearest), metal::dot(offset, facing), facing, 0.0F, nearest, false, index};
    };
    const auto arced = [&] {
        const float side = metal::copysign(1.0F, bulge);
        const float squared = bulge * bulge;
        const float radius = span * (1.0F + squared) / (4.0F * metal::abs(bulge));
        const float shift = span * (1.0F - squared) / (4.0F * bulge);
        const float2 spoke = offset - 0.5F * chord + facing * shift;
        const float distance = metal::max(metal::length(spoke), FLT_MIN);
        const float level = (metal::dot(offset, offset - chord) + 2.0F * shift * metal::dot(offset, facing)) / (distance + radius);
        const float2 outward = spoke / distance;
        const bool facing_arc = metal::dot(outward, facing) * side * (1.0F + squared) >= 1.0F - squared;
        const float2 nearest = facing_arc ? level * outward : metal::dot(offset, heading) < 0.5F * span ? offset : at - to;
        return Unit_side{metal::length(nearest), side * level, side * outward, side / distance, nearest, level < 0.0F && metal::dot(offset, facing) * side > 0.0F, index};
    };
    return span > 0.0F ? bulge == 0.0F ? straight() : arced() : Unit_side{};
}

inline auto Unit_contour::extended(const float3 next, const float2 place, const uint index) const -> Unit_contour {
    const Unit_side side = unit_side(last, next.xy, place, index);
    const bool crossed = (last.y > place.y) != (next.y > place.y) && place.x < last.x + (place.y - last.y) * (next.x - last.x) / (next.y - last.y);
    const bool nearest = side.reach < first.reach;
    return {nearest ? side : first, nearest ? first : side.reach < second.reach ? side : second, next, (inside != crossed) != side.beyond};
}

inline auto Surface_corner::rounded(const float mean) const -> Surface_corner { return with<&Surface_corner::radius>(*this, metal::max(radius, metal::min(draw * mean, limit))); }

inline auto Surface_corner::distance() const -> Dual<2> {
    const Dual<2> x = across.field();
    const Dual<2> y = along.field() + radius * tangent.field();
    return y.value > 0.0F ? length(x + radius, y) - radius : x;
}

static inline auto unit_corner(const Dual<2> across, const Dual<2> along, const Dual<2> tangent, const uint2 words, const uint meeting, const float2 half_extent) -> Surface_corner {
    const float draw = -metal::log(unit_draws(pcg(uint3(words, meeting))).x);
    return {across, along, tangent, draw, metal::min(half_extent.x, half_extent.y), 0.0F, 1.0F};
}

template <typename Inset>
inline auto Unit_contour::outline(const Surface_location at, const uint count, const Inset inset, const uint2 words, const float2 half_extent) const -> Surface_corner {
    const Dual<2> turn = first.turning(at);
    const Dual<2> shift = inset(unit_direction(first.normal, turn));
    const auto plain = [&] {
        const float sign = inside ? -1.0F : 1.0F;
        const float2 normal = first.reach > 0.0F ? first.nearest * (sign / first.reach) : first.normal;
        const float bend = first.reach > metal::abs(first.level) + FLT_EPSILON * first.reach ? sign / first.reach : first.bend;
        const Unit_side closest{first.reach, sign * first.reach, normal, bend};
        return Surface_corner{.across = closest.measured(at) + shift};
    };
    const float ahead = (first.index + 1U) % count == second.index ? 1.0F : (second.index + 1U) % count == first.index ? -1.0F : 0.0F;
    const float sine = wedge(first.normal, second.normal);
    const auto cornered = [&] {
        const Dual<2> next = second.turning(at);
        const Dual<2> angle = next - turn;
        const float alignment = metal::clamp(metal::dot(first.normal, second.normal), -1.0F, 1.0F);
        const Dual<2> cosine = angle.mapped(alignment, -sine, -alignment);
        const Dual<2> span = abs(angle.mapped(sine, alignment, -sine));
        const Dual<2> tangent = alignment > 0.0F ? span / (1.0F + cosine) : (1.0F - cosine) / span;
        const Dual<2> x = first.measured(at) + shift;
        const Dual<2> y = second.measured(at) + inset(unit_direction(second.normal, next));
        const Dual<2> across = max(x, y);
        const Dual<2> along = ((x.value >= y.value ? y : x) - cosine * across) / span;
        return unit_corner(across, along, tangent, words, ahead > 0.0F ? first.index : second.index, half_extent);
    };
    return ahead * sine > metal::sqrt(FLT_EPSILON) ? cornered() : plain();
}

template <typename Inset>
static inline auto unit_box(const Surface_location at, const float2 half_extent, const Inset inset, const uint2 words) -> Surface_corner {
    const bool2 beyond = at.point.xy >= 0.0F;
    const float2 side = metal::select(float2(-1.0F), float2(1.0F), beyond);
    const float2 across(side.x, 0.0F);
    const float2 up(0.0F, side.y);
    const Dual<2> x = plane_axis(at, across) + (inset(unit_direction(across, 0.0F)) - half_extent.x);
    const Dual<2> y = plane_axis(at, up) + (inset(unit_direction(up, 0.0F)) - half_extent.y);
    return unit_corner(max(x, y), x.value >= y.value ? y : x, 1.0F, words, uint(beyond.x) + 2U * uint(beyond.y), half_extent);
}

// --- [FACE_PROFILES]

static inline auto unit_coverage(const Dual<2> edge, const float blend = 0.0F) -> Dual<2> { return coverage(edge, metal::sqrt(blend * blend + metal::max(edge.slope_variance(), 0.0F))); }

static inline auto power_cap(const Dual<2> across, const float exponent, const bool symmetric) -> Dual<2> {
    const Dual<2> width = sqrt(max(across.slope_energy().without_unresolved_variance(), 0.0F));
    const auto section = [&] { return 1.0F - powr(symmetric ? min(abs(across), 1.0F) : saturate(across), exponent); };
    const auto integrated = [&] {
        const float start = symmetric ? -1.0F : 0.0F;
        const float2 ends = across.value + width.value * float2(-0.5F, 0.5F);
        const float2 t = metal::clamp(ends, start, 1.0F);
        const float2 limits = metal::saturate(0.5F + (float2(start, 1.0F) - across.value) / width.value);
        const float span = limits.y - limits.x;
        const float2 power = metal::powr(metal::abs(t), exponent);
        const float sum = t.x + t.y;
        const float rate = exponent == 2.0F ? -sum * span : exponent == 1.0F && t.x * t.y >= 0.0F ? -metal::sign(sum) * span : (power.x - power.y) / width.value;
        const float mean = (symmetric ? 0.0F : limits.x) + span - 0.5F * ((power.x + power.y) * span - sum * rate) / (exponent + 1.0F);
        const float spread = (1.0F - 0.5F * (power.x + power.y) - mean) / width.value;
        const float2 slopes = metal::select(float2(0.0F), -exponent * safe_div(power, t), ends > start && ends < 1.0F);
        const float bend = (slopes.y - slopes.x) / width.value;
        const float mixed = (0.5F * (slopes.x + slopes.y) - rate) / width.value;
        const float widening = 0.25F * bend - 2.0F * spread / width.value;
        const Dual<2> profile(mean, float2(rate, spread), metal::float2x2(float2(bend, mixed), float2(mixed, widening)));
        const float2 energy = safe_div(power * power, t);
        const float steepness = exponent == 1.0F ? span : exponent * exponent * (energy.y - energy.x) / ((2.0F * exponent - 1.0F) * width.value);
        const float variance = exponent > 0.5F ? metal::fdim(steepness, rate * rate) : 12.0F * spread * spread;
        return composed<2>(profile, Dual_vector<2, 2>{{{across, width}}}) + hidden(across, variance);
    };
    return width.value > metal::sqrt(FLT_EPSILON) ? integrated() : section();
}

inline auto material_edge_section::fall(const Dual<2> across, const float below) const -> Dual<2> {
    const auto bevel = [&] {
        const float profile = metal::max(fullness, 0.1F);
        return swept([&](const Dual<2> at) { return -depth * rounded(saturate(1.0F + at / width), profile); }, across);
    };
    const Dual<2> open = unit_coverage(-across);
    return (depth > 0.0F && width > 0.0F ? bevel() : open * -depth) - open.without_unresolved_variance() * below;
}

inline auto material_breaks::lost(const Dual<2> outline, const Dual<2> face, const Surface_location stock, const uint key) const -> Unit_damage {
    constexpr float least = 0.5F;
    const float reach = metal::sqrt(1.0F + farthest_deviation * jag);
    const auto chipped = [&] {
        const Dual_vector<2, 2> normal = unit_normal(stock, outline);
        const Dual<2> jagged = min(ruggedness(stock, size, raggedness, branch(key, 1U)) * jag, farthest_deviation * jag);
        const auto bitten = [&](const Unit_damage held, const Strewn<2> bite) {
            const Dual<2> middle = outline + (least - dot(normal, bite.local)) * bite.radius;
            const Dual<2> attached = unit_coverage(-middle);
            const Dual<2> cut = (1.0F - length_squared(bite.local) + jagged) * (slope * bite.radius);
            return Unit_damage{max(held.loss, cut * attached), max(held.wear, coverage(-cut) * attached)};
        };
        const auto deeper = [](const Unit_damage held, const Unit_damage drawn, const Strewn_level level) {
            return Unit_damage{max(held.loss, drawn.loss * level.seen), max(held.wear, drawn.wear * level.seen)};
        };
        const Strewing law{.share = share, .size = size, .least = least, .levels = halvings + 1U, .stray = reach - 1.0F};
        const Unit_damage damage = strewn<2>(law, stock, branch(key, 2U), Unit_damage{}, bitten, deeper);
        return Unit_damage{damage.loss * face, damage.wear * face};
    };
    return share * size * slope * face.value > 0.0F && outline.value > -0.5F * size * (least + reach) - metal::length(outline.slope) ? chipped() : Unit_damage{};
}

inline auto material_crown::raised(const Surface_location within, const float2 half_extent) const -> Dual<2> {
    const auto arched = [&](const float height, const Dual<2> across, const uint count) {
        const float step = metal::clamp(metal::floor(0.5F * (across.value + 1.0F) * float(count)), 0.0F, float(count - 1U));
        const Dual<2> local = across * float(count) - (2.0F * step + 1.0F - float(count));
        const Dual<2> seen = noise_visibility(0.5F * length(gradient(local.without_unresolved_variance())));
        const Dual<2> level = height * power_cap(local / share, fullness, true);
        const float steepness = height * height * fullness * fullness / ((2.0F * fullness - 1.0F) * share);
        return mix(Dual<2>(height * share * fullness / (fullness + 1.0F)), level, seen) + hidden(local, steepness, seen.value);
    };
    const Dual<2> along = plane_axis(within, float2(1.0F, 0.0F)) * (1.0F / half_extent.x);
    const Dual<2> up = plane_axis(within, float2(0.0F, 1.0F)) * (1.0F / half_extent.y);
    return (rise.x != 0.0F ? arched(rise.x, along, metal::max(rolls, 1U)) : Dual<2>()) + (rise.y != 0.0F ? arched(rise.y, up, 1U) : Dual<2>());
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
        return Surface_location{float3(at.point.xy + amplitude * sway.offset, at.point.z), stretched(at.dx), stretched(at.dy)};
    };
    return tolerance.drift * tolerance.span > 0.0F ? moved() : at;
}

static inline auto turned_by(const metal::float2x2 frame, const Surface_location at) -> Surface_location {
    const auto turn = [&](const float3 step) { return float3(frame * step.xy, step.z); };
    return {turn(at.point), turn(at.dx), turn(at.dy)};
}

static inline auto outline_variation(const material_tolerance tolerance, const float2 period, const Surface_location at, const uint seed) -> Dual_vector<2, 2> {
    const auto drawn = [&] {
        const float reach = metal::max(tolerance.reach, finest_relief);
        const float detail = metal::log2(reach / finest_relief);
        const float keep = tolerance.raggedness;
        const float gain = tolerance.wander * summed_octaves(keep, detail + 1.0F) / (noise_deviation * metal::sqrt(summed_octaves(keep * keep, detail + 1.0F)));
        const metal::float2x2 pixel(at.dx.xy, at.dy.xy);
        const auto field = [&](const int lane) {
            const auto wave = fbm(branch(seed, uint(lane)), {.detail = detail, .roughness = keep, .lacunarity = 2.0F}).repeating(period, reach);
            return wave(at.point.xy, pixel).pulled_back(pixel) * gain;
        };
        return Dual_vector<2, 2>::made(field);
    };
    return tolerance.wander * tolerance.reach > 0.0F ? drawn() : Dual_vector<2, 2>{};
}

template <typename Forming>
struct Unit_layout {
    const material_units& units;
    Unit_module grid;
    Surface_location at;
    float margin;
    Forming forming;
    Dual_vector<2, 2> variation;

    // --- [ADDRESSES]

    auto grain() const -> float2 { return grid.pitch * grid.stretch * metal::sqrt(FLT_EPSILON); }

    auto homed(const float2 place) const -> float2 { return place - grid.period * metal::floor(safe_div(place + 0.5F * grain(), grid.period)); }

    auto address(const float2 place) const -> int2 { return lattice_at(homed(place) / grain() + 0.5F).cell; }

    auto departed(const float2 place) const -> float2 {
        const auto moved = [&] { return place + units.scatter * grid.pitch * (2.0F * unit_draws(int4(address(place), 0, 1), units.seed).xy - 1.0F); };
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
        uint part;
        float2 middle;
        float2 half_extent;
        float2 axis;
        uint corners = 0U;
        metal::array<float3, 4> sett = {};
        Dual<2> cover = -INFINITY;
        float2 sector = 0.0F;
        float rise = 0.0F;

        static auto boxed(const int4 name, const uint part, const float2 low, const float2 high) -> Place {
            const float2 size = metal::abs(high - low);
            return {name, part, 0.5F * (low + high), 0.5F * size, size.x >= size.y ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F)};
        }

        static auto wedge_shaped(const int4 name,
            const uint part,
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
                .part = part,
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

    auto projected(const uint4 words, const float2 middle) const -> Projection {
        const Unit_pose pose = units.tolerance.posed(words, 0.5F * units.joint);
        const Surface_location offset{float3(at.point.xy - middle - pose.shift, at.point.z), at.dx, at.dy};
        return {pose, turned_by(metal::transpose(pose.turned), offset)};
    }

    auto contact(const Unit_pair held, const Place place, const Projection view, const Unit_contour contour) const -> Unit_pair {
        const Unit_pose pose = view.pose;
        const Unit_distortion distortion = forming(metal::max(pose.words.x, 1U), homed(place.middle), grid.period);
        const float2 setback = grid.spare + 2.0F * distortion.shrinkage;
        const metal::float2x2 axes = rotation(place.axis);
        const auto inset = [&](const Dual_vector<2, 2> normal) {
            const Dual<2> shrinkage = abs(dot(normal, axes[0])) * setback.x + abs(dot(normal, axes[1])) * setback.y;
            return 0.5F * (length(normal * units.joint) + shrinkage) - abs(normal[0]) * pose.growth.x - abs(normal[1]) * pose.growth.y;
        };
        const Surface_corner sides =
            place.corners > 0U ? contour.outline(view.local, place.corners, inset, pose.words.xy, place.half_extent) : unit_box(view.local, place.half_extent, inset, pose.words.xy);
        const Surface_corner corner = sides.rounded(units.edge.corner);
        const float2 direction = bearing(math_tau * unit_draws(pose.words).w);
        const float distance = corner.distance().value + metal::dot(variation.value(), direction);
        const bool clipped = place.cover.value >= distance;
        return held.met(
            {metal::max(place.cover.value, distance),
                clipped ? Surface_corner{.across = place.cover} : corner,
                clipped ? float2(0.0F) : direction,
                place.middle,
                place.half_extent,
                place.axis,
                place.sector,
                pose.words,
                place.part,
                place.rise,
                distortion});
    }

    auto met(const Unit_pair held, const Place place) const -> Unit_pair {
        const auto evaluated = [&] {
            const Projection view = projected(hashed(place.name, units.seed), place.middle);
            const auto traced = [&] {
                const float2 point = view.local.point.xy + place.middle;
                return fold(Steps<4U>(place.corners), Unit_contour{{}, {}, place.sett[place.corners - 1U], false}, [&](const uint side, const Unit_contour contour) {
                    return contour.extended(place.sett[side], point, side);
                });
            };
            return contact(held, place, view, place.corners > 0U ? traced() : Unit_contour{});
        };
        return near(place.middle, place.half_extent) && place.cover.value < margin ? evaluated() : held;
    }

    auto finished(const Unit_contact found) const -> Unit {
        const Projection view = projected(found.words, found.middle);
        const Unit_pose pose = view.pose;
        const Surface_location local = view.local;
        const float2 center = homed(found.middle);
        const float2 setback = grid.spare + 2.0F * found.distortion.shrinkage;
        const metal::float2x2 axes = rotation(found.axis);
        const metal::float2x2 framed = metal::transpose(axes);
        const metal::float2x2 turn = rotation(math_tau * metal::floor(pose.facing * float(units.turns)) / float(metal::max(units.turns, 1U)));
        const metal::float2x2 seated = turn * framed;
        const metal::float2x2 unseated = metal::transpose(seated);
        const Surface_location within = turned_by(seated, local);
        const Surface_location stock{within.point + float3(seated * center, 0.0F) + (pose.slab - 0.5F) * float3(units.cut), within.dx, within.dy};
        const auto bounds = [](const metal::float2x2 frame, const float2 size) { return metal::max(metal::abs(frame[0]) * size.x + metal::abs(frame[1]) * size.y, finest_relief); };
        const bool curved = found.sector.x > 0.0F;
        const float2 extent = curved ? metal::max(found.sector, finest_relief) : bounds(framed, found.half_extent);
        const float2 interval(metal::length(axes[0] * units.joint), metal::length(axes[1] * units.joint));
        const float2 taken = metal::saturate(1.0F - (interval + setback) / (2.0F * extent));
        const float2 growth(metal::dot(metal::abs(axes[0]), pose.growth), metal::dot(metal::abs(axes[1]), pose.growth));
        const float2 solid = metal::max(extent - 0.5F * (interval + setback) + growth, finest_relief);
        const auto crowned = [&] {
            const Surface_location face = turned_by(framed, local);
            const material_crown warp{.rise = found.distortion.bow, .fullness = 2.0F, .share = 1.0F, .rolls = 1U};
            return (units.crown.rolls > 0U ? units.crown.raised(face, extent) : Dual<2>()) + warp.raised(face, extent);
        };
        const float2 span = local.span().xy * 0.5F / metal::max(found.half_extent, finest_relief);
        const float visible = noise_visibility(metal::max(span.x, span.y));
        const Dual<2> leaned = plane_axis(local, units.lap + pose.lean) + pose.proud;
        const Dual<2> face = leaned * visible + hidden(leaned, 1.0F, visible) + found.rise;
        return {
            found.corner.distance() + dot(variation, found.direction),
            face + (units.crown.rolls > 0U || metal::any(found.distortion.bow != 0.0F) ? crowned() : Dual<2>()),
            setback,
            within,
            curved ? bounds(turn, extent) : bounds(seated, found.half_extent),
            1.0F - taken.x * taken.y,
            stock,
            metal::max(pose.words.x, 1U),
            found.part,
            center,
            bounds(turn, solid),
            pose.turned * unseated[0],
            found.rise,
            metal::all(found.direction == 0.0F)
        };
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
        const float own = grid.stretch.x * metal::dot(float2(part.pitch), grid.pitch);
        const float closed = Lattice_repeat::fitted(grid.period, float2(own)).pitch.x;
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
        const auto staggered = [&] { return laid + float2(units.stagger * grid.pitch.x * (2.0F * unit_draws(int4(address(float2(0.0F, unit.middle.y + laid.y)), 0, 6), units.seed).x - 1.0F), 0.0F); };
        const float2 from = units.stagger > 0.0F && part.step[0].y == 0.0F ? staggered() : laid;
        const float2 offset = at.point.xy - unit.middle - from;
        const float2 reach = unit.half_extent + margin;
        const float2 across = span(offset.x, part.step[0].x, reach.x);
        const float2 along = span(offset.y, part.step[0].y, reach.y);
        const Run columns = Run::within(float2(metal::max(across.x, along.x), metal::min(across.y, along.y)));
        return {from, columns.first, columns.count};
    }

    auto place_unit(const Cell_part part, const Repeating_unit unit, const float2 moved, const Dual<2> trim) const -> Place {
        const float2 center = unit.middle + moved;
        const material_cell_part details = units.cell.parts[part.index];
        const int4 name(address(center), int(part.index), 0);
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

        auto met(const Impression next) const -> Nearest { return next.distance < first.distance ? Nearest{next, first} : next.distance < second.distance ? Nearest{first, next} : *this; }
    };

    struct Impressions {
        Unit_points center;
        Unit_points extent;
        Unit_points axis;
        Unit_points local;
        Unit_points growth;
        uint4 keys;
    };

    auto cell_keys(const Unit_points points, const uint index, const uint kind) const -> uint4 {
        const auto components = [&](const float4 places, const int axis) {
            const float width = grain()[axis];
            const float period = grid.period[axis];
            const float4 local = period > 0.0F ? places - period * metal::floor((places + 0.5F * width) / period) : places;
            return wrap_hash_cell<uint4>(metal::floor(local / width + 0.5F));
        };
        const uint4 across = mixed_word(cell_root(units.seed) + components(points.x, 0));
        const uint4 along = mixed_word(across + components(points.y, 1));
        return mixed_word(mixed_word(along + index) + kind);
    }

    auto displaced(const Unit_points points, const int axis) const -> float4 {
        const float4 position = axis == 0 ? points.x : points.y;
        const auto moved = [&] { return position + units.scatter[axis] * grid.pitch[axis] * (2.0F * unit_draws(cell_word(cell_keys(points, 0U, 1U), axis)) - 1.0F); };
        return units.scatter[axis] > 0.0F ? moved() : position;
    }

    [[gnu::always_inline]] auto impressions(const Cell_part part, const Repeating_unit unit, const Unit_points moved) const -> Impressions {
        const Unit_points middle = moved + unit.middle;
        const uint4 keys = cell_keys(middle, part.index, 0U);
        const float2 low = corner(part, 0U);
        const float2 high = corner(part, 1U);
        const auto rectangle = [&] {
            const auto limit = [&](const float2 end) { return Unit_points{displaced(moved + float2(end.x, unit.middle.y), 0), displaced(moved + float2(unit.middle.x, end.y), 1)}; };
            const Unit_points a = limit(low);
            const Unit_points b = limit(high);
            const Unit_points size{metal::abs(b.x - a.x), metal::abs(b.y - a.y)};
            return Impressions{(a + b) * 0.5F, size * 0.5F, {float4(size.x >= size.y), float4(size.x < size.y)}, {}, {}, keys};
        };
        const auto polygon = [&] { return Impressions{middle, Unit_points::along(unit.half_extent, 1.0F), Unit_points::along(safe_normalize(high - low), 1.0F), {}, {}, keys}; };
        const Impressions shape = part.count == 2U ? rectangle() : polygon();
        const auto spread = [&](const int axis) { return normal_quantile(unit_draws(cell_word(keys, axis))); };
        const auto shifted = [&](const int axis) {
            const float slack = 0.5F * units.joint[axis];
            return metal::clamp(spread(axis) * units.tolerance.shift[axis], -slack, slack);
        };
        const Unit_points relative{at.point.x - shape.center.x - shifted(0), at.point.y - shape.center.y - shifted(1)};
        const uint4 angles = lanes_of<4, uint>([&](const int lane) { return pcg(cell_words(keys[lane])).x; });
        const float4 turn = normal_quantile(unit_draws(angles)) * units.tolerance.turn;
        const Unit_points axis{metal::cos(turn), metal::sin(turn)};
        const Unit_points local{relative.dot(axis), axis.dot(relative.turned())};
        const Unit_points growth{0.5F * spread(2) * units.tolerance.size.x, 0.5F * spread(3) * units.tolerance.size.y};
        return with<&Impressions::local, &Impressions::growth>(shape, local, growth);
    }

    auto distances(const Impressions& shape, const Unit_contours& contour, const uint count) const -> float4 {
        const auto homed_axis = [&](const float4 positions, const int axis) {
            const float period = grid.period[axis];
            return period > 0.0F ? positions - period * metal::floor((positions + 0.5F * grain()[axis]) / period) : positions;
        };
        const Unit_points centers{homed_axis(shape.center.x, 0), homed_axis(shape.center.y, 1)};
        const Unit_points widths = forming(metal::max(cell_word(shape.keys, 0), 1U), centers, grid.period) * 2.0F + grid.spare;
        const auto radius = [&](const uint4 index) {
            const uint4 words = lanes_of<4, uint>([&](const int lane) { return pcg(uint3(cell_words(shape.keys[lane]).xy, index[lane])).x; });
            return metal::min(-units.edge.corner * metal::log(unit_draws(words)), metal::min(shape.extent.x, shape.extent.y));
        };
        const auto rectangle = [&] {
            const float4 x = metal::abs(shape.local.x) + (0.5F * (units.joint.x + shape.axis.x * widths.x + shape.axis.y * widths.y) - shape.growth.x - shape.extent.x);
            const float4 y = metal::abs(shape.local.y) + (0.5F * (units.joint.y + shape.axis.y * widths.x + shape.axis.x * widths.y) - shape.growth.y - shape.extent.y);
            const float4 round = radius(uint4(shape.local.x >= 0.0F) + 2U * uint4(shape.local.y >= 0.0F));
            const Unit_points from{x + round, y + round};
            return metal::select(metal::max(x, y), from.length() - round, metal::min(x, y) > -round);
        };
        const auto polygon = [&] {
            const auto inset = [&](const Unit_points normal) {
                const Unit_points joint{normal.x * units.joint.x, normal.y * units.joint.y};
                const float4 stock = metal::abs(normal.dot(shape.axis)) * widths.x + metal::abs(shape.axis.dot(normal.turned())) * widths.y;
                return 0.5F * (joint.length() + stock) - metal::abs(normal.x) * shape.growth.x - metal::abs(normal.y) * shape.growth.y;
            };
            const Unit_sides a = contour.first;
            const Unit_sides b = contour.second;
            const float4 first = inset(a.normal);
            const float4 second = inset(b.normal);
            const float4 plain = first + metal::select(float4(1.0F), float4(-1.0F), contour.inside) * metal::sqrt(a.reach);
            const bool4 ahead = (a.end + 1U) % count == b.end;
            const bool4 behind = (b.end + 1U) % count == a.end;
            const float4 sine = a.normal.dot(b.normal.turned());
            const float4 cosine = metal::clamp(a.normal.dot(b.normal), -1.0F, 1.0F);
            const bool4 cornered = (ahead && sine > metal::sqrt(FLT_EPSILON)) || (behind && sine < -metal::sqrt(FLT_EPSILON));
            const float4 round = radius(metal::select(b.end, a.end, ahead));
            const float4 x = a.level + first + round;
            const float4 y = b.level + second + round;
            const Unit_points from{x, safe_div(y - cosine * x, sine)};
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
        const Projection view = projected(hashed(place.name, units.seed), place.middle);
        const auto traced = [&] {
            const auto corner_point = [&](const uint index) { return float3(departed(corner(part, index) + hit.moved), units.cell.corners[part.first + index].bulge); };
            const Unit_contour start{{}, {}, corner_point(part.count - 1U), false};
            return fold(Steps<material_cell_corners>(part.count), start, [&](const uint index, const Unit_contour held) {
                return held.extended(corner_point(index), view.local.point.xy + place.middle, index);
            });
        };
        return contact(pair, place, view, place.corners > 0U ? traced() : Unit_contour{});
    }

    auto repeated(const Dual<2> trim) const -> Unit_pair {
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
            Unit_contours contour = {};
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
                const Unit_points moved = Unit_points::along(part.step[0], float4(int4(columns) + current.row.first)) + current.row.from;
                const bool start = current.side == 0U;
                const Impressions shape = start ? impressions(part, current.unit, moved) : current.shape;
                const auto outlined = [&] {
                    const auto vertices = [&](const uint index) {
                        const Unit_points points = moved + corner(part, index);
                        const auto scattered = [&] {
                            const uint4 keys = cell_keys(points, 0U, 1U);
                            const auto shift = [&](const int axis) { return units.scatter[axis] * grid.pitch[axis] * (2.0F * unit_draws(cell_word(keys, axis)) - 1.0F); };
                            return points + Unit_points{shift(0), shift(1)};
                        };
                        return metal::any(units.scatter > 0.0F) ? scattered() : points;
                    };
                    const uint from = start ? part.count - 1U : current.side - 1U;
                    const Unit_contours contour = start ? Unit_contours{{}, {}, vertices(from), bool4(false)} : current.contour;
                    const Unit_points point = shape.local + shape.center;
                    const auto added = [&](const Unit_contours& prior, const uint start_index, const uint end_index)
                                           __attribute__((always_inline)) { return prior.extended(vertices(end_index), point, units.cell.corners[part.first + start_index].bulge, end_index); };
                    const Unit_contours first = added(contour, from, current.side);
                    const Unit_contours second = added(first, current.side, current.side + 1U);
                    return current.side + 3U == part.count ? added(second, current.side + 1U, current.side + 2U) : second;
                };
                const Unit_contours contour = part.count > 2U ? outlined() : Unit_contours{};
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
        const Unit_pair first = found.first.distance < FLT_MAX ? resolved(found.first, trim, {}) : Unit_pair{};
        return found.second.distance < FLT_MAX ? resolved(found.second, trim, first) : first;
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
        const float2 module = grid.pitch * grid.stretch;
        const int2 cell = int2(metal::floor(at.point.xy / module)) + int2(int(index % 3U), int(index / 3U)) - 1;
        const int odd = (cell.x + cell.y) & 1;
        const auto crossing = [&](const int x, const int y) { return departed(float2(cell + int2(x, y)) * module); };
        return {int4(address(float2(cell) * module), 0, 0), float4(crossing(0, 1 - odd).x, crossing(odd, 0).y, crossing(1, odd).x, crossing(1 - odd, 1).y), true};
    }

    auto halved(const Block whole, const uint path) const -> Block {
        return fold(Steps<material_ashlar_divisions>(units.divisions), whole, [&](const uint level, const Block parent) {
            const uint node = (1U << level) + (path & ((1U << level) - 1U));
            const bool beyond = ((path >> level) & 1U) != 0U;
            const float2 size = parent.box.zw - parent.box.xy;
            const float2 draw = unit_draws(int4(whole.name.xy, int(node), 2), units.seed).xy;
            const bool2 across(size.x >= size.y, size.x < size.y);
            const bool split = draw.x < 1.0F - safe_div(metal::min(size.x, size.y), metal::max(size.x, size.y));
            const float2 cut = parent.box.xy + size * (0.5F + 0.5F * units.scatter * (2.0F * draw.y - 1.0F));
            const float4 half_box = beyond ? float4(metal::select(parent.box.xy, cut, across), parent.box.zw) : float4(parent.box.xy, metal::select(parent.box.zw, cut, across));
            return split ? Block{parent.name, half_box, parent.whole} : Block{parent.name, parent.box, parent.whole && !beyond};
        });
    }

    template <typename Consider>
    auto ashlar(const Consider consider) const -> Unit_pair {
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
        const float2 pitch = grid.pitch * grid.stretch * float2(1.0F, 0.5F);
        const float radius = metal::max(0.5F * pitch.x, pitch.y);
        return {pitch, radius, Run::within((at.point.y + float2(-radius - margin, radius + margin)) / pitch.y)};
    }

    auto sett(const Fan fan, const uint visit) const -> Place {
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
            const Unit_side boundary{distance, sign * (distance - radius), outward, sign / distance};
            return boundary.measured(at) + 0.5F * length(unit_direction(outward, boundary.turning(at)) * units.joint);
        };
        const int line = fan.lines.first + int(visit / 4U);
        const int column = nearest_column(line);
        const float2 tip = center(line, column) + float2(0.0F, radius);
        const float2 spoke = place - tip;
        const float distance = metal::length(spoke) / ring;
        const float turn = metal::fract(metal::precise::atan2(spoke.y, spoke.x) / math_tau);
        const int level = int(distance) + int(visit / 2U % 2U) * (metal::fract(distance) < 0.5F ? -1 : 1);
        const int count = int(metal::rint(math_tau * (float(metal::max(level, 0)) + 0.5F)));
        const int2 named = address(center(line, column));
        const float along = metal::fract(turn - unit_draws(int4(named, level, 4), units.seed).x) * float(count);
        const int index = int(metal::floor(along)) + int(visit % 2U) * (metal::fract(along) < 0.5F ? -1 : 1);
        const float2 radial = bearing(math_tau * (turn + (float(index) + 0.5F - along) / float(count)));
        const float inner = float(level) * ring;
        const Dual<2> cover = max(rimmed(line, 1.0F), max(rimmed(line + 1, -1.0F), rimmed(line + 2, -1.0F)));
        return level >= 0 ? Place::wedge_shaped(int4(named, level, 5 + (index + count) % count), 0U, tip + radial * (inner + 0.5F * ring), radial, inner, ring, M_PI_F / float(count), false, cover)
                          : Place{};
    }

    template <typename Consider>
    auto setts(const Consider consider) const -> Unit_pair {
        const Fan fan = fanned();
        return fold(Steps<4U * material_unit_window>(4U * fan.lines.count), Unit_pair{}, [&](const uint visit, const Unit_pair held) {
            const Place place = sett(fan, visit);
            return place.corners > 0U ? consider(held, place) : held;
        });
    }

    // --- [ARCHES]

    auto arched() const -> Arch_ring {
        const material_arch arch = units.arch;
        const float half_span = 0.5F * arch.span;
        const float rise = metal::min(arch.rise, half_span);
        const float radius = 0.5F * (rise + half_span * (half_span / rise));
        const float spring = radius - rise;
        const float width = arch.ring > 0.0F ? arch.ring : grid.pitch.x * grid.stretch.x;
        const float2 relative = at.point.xy - arch.spring - float2(0.0F, 0.5F * (rise + width - arch.jamb));
        const float2 fits(arch.span + 2.0F * width, rise + width + arch.jamb);
        const float2 period = metal::select(float2(0.0F), grid.period, grid.period >= fits);
        const float2 repeat = period * metal::rint(safe_div(relative, period));
        const float2 crown = arch.spring + repeat + float2(0.0F, rise);
        return {{at.point - float3(crown, 0.0F), at.dx, at.dy}, crown, radius, width, metal::precise::atan2(half_span, spring), rise, half_span, arch.jamb};
    }

    auto voussoirs(const Arch_ring ring, const Unit_pair start) const -> Unit_pair {
        const float pitch = grid.pitch.y * grid.stretch.y;
        const float middle_radius = ring.radius + 0.5F * ring.width;
        const float sweep = 2.0F * ring.half_sweep;
        const uint pairs = Steps<material_arch_units / 2U>(metal::rint((sweep * middle_radius / pitch - 1.0F) * 0.5F)).count;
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
            return met(held,
                Place::wedge_shaped(
                    int4(address(ring.crown), index, -1), units.arch.kind, ring.point(yaw, 0.5F * ring.width), float2(-heading.y, heading.x), ring.radius, ring.width, 0.5F * step, true));
        };
        return fold(Steps<material_unit_window>(nearby.count), start, addressable);
    }

    // --- [SEARCH]

    auto nearest(const Dual<2> trim) const -> Unit_pair {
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

inline auto material_units::module(const Pattern_period period) const -> Unit_module {
    constexpr uint longest = 64U;
    const float2 asked = metal::max(size + joint, finest_relief);
    const bool celled = tessellation == material_tessellation_cell;
    const bool woven = metal::any(float4(cell.along).zw != 0.0F) && metal::any(period.length > 0.0F);
    const float ratio = !celled ? 0.0F : cell.ratio > 0.0F ? cell.ratio : woven ? metal::rint(asked.x / asked.y) : 0.0F;
    const float height = ratio > 0.0F ? metal::max(asked.y, asked.x / ratio) : asked.y;
    const float2 pitch(ratio > 0.0F ? ratio * height : asked.x, height);
    const Unit_module loose{pitch, pitch - asked, float2(1.0F), float2(0.0F)};
    const float2 along = loose.place(float4(cell.along));
    const float2 up = loose.place(float4(cell.up));
    const auto closed = [&](const float2 first, const float2 second) {
        const float shift = safe_div(-second.y, first.y);
        const auto winding = [&](const uint rows) { return metal::rint(float(rows) * shift); };
        const auto open = [&](const uint rows) {
            const float stated = float(rows) * shift;
            return metal::abs(stated - winding(rows)) > 4.0F * FLT_EPSILON * metal::max(1.0F, metal::abs(stated));
        };
        const uint rows = fold(Steps<longest>(), 1U, [](const uint, const uint held) { return held + 1U; }, open);
        return first.y == 0.0F ? metal::abs(first.x) : rows <= longest ? metal::abs(winding(rows) * first.x + float(rows) * second.x) : 0.0F;
    };
    const bool2 requested = period.length > 0.0F && angle == 0.0F;
    const float2 repeat = celled && metal::any(requested) ? float2(closed(along, up), closed(along.yx, up.yx)) : pitch * (tessellation == material_tessellation_ashlar ? 2.0F : 1.0F);
    const Lattice_repeat fitted = Lattice_repeat::fitted({metal::select(float2(0.0F), period.length, requested), period.stretch}, repeat);
    return {pitch, loose.spare, safe_div(fitted.pitch, repeat, float2(1.0F)), metal::select(float2(0.0F), period.length, fitted.count > 0.0F)};
}

template <typename Forming>
inline auto material_units::laid(const Surface_state held, const Forming forming) const -> Laid_unit {
    const Unit_module grid = module(held.period);
    const Surface_location place{held.site.point - float3(origin, 0.0F), held.site.dx, held.site.dy};
    const Surface_location at = swayed(tolerance, grid.period, seed, turned_by(metal::transpose(rotation(angle)), place));
    const float margin = metal::max(joint.x, joint.y) + metal::max(grid.spare.x, grid.spare.y)
                         + farthest_deviation * (metal::length(tolerance.shift) + metal::length(tolerance.size) + tolerance.wander)
                         + metal::min(metal::max(at.span().x, at.span().y), metal::max(grid.pitch.x, grid.pitch.y));
    const Unit_layout<Forming> layout{*this, grid, at, margin, forming, outline_variation(tolerance, grid.period, at, branch(seed, 3U))};

    struct Arch_cut {
        Arch_ring ring;
        Dual<2> aperture = INFINITY;
        Dual<2> trim = -INFINITY;
        bool voussoirs{};
    };

    const bool arched = arch.span > 0.0F && arch.rise > 0.0F;
    const auto pierce = [&] {
        const Arch_ring ring = layout.arched();
        const Dual<2> radial = ring.distance();
        const Dual<2> aperture = ring.aperture(radial);
        const Dual<2> band = ring.band(radial);
        const Dual<2> trim = -min(band, aperture);
        const Dual_vector<2, 2> normal = unit_normal(at, trim);
        const Dual<2> clip = trim + 0.5F * length(normal * joint);
        return Arch_cut{ring, aperture, clip, band.value < margin};
    };
    const Arch_cut opening = arched ? pierce() : Arch_cut{};
    const Unit_pair wall = opening.trim.value < margin ? layout.nearest(opening.trim) : Unit_pair{};
    const Unit_pair pair = opening.voussoirs ? layout.voussoirs(opening.ring, wall) : wall;
    const Unit unit = pair.first.distance < FLT_MAX ? layout.finished(pair.first) : Unit{.edge = margin, .within = at, .half_extent = 0.5F * grid.pitch, .open = 1.0F, .stock = at};
    const bool joined = pair.second.distance < FLT_MAX;
    const Unit neighbor = joined ? layout.finished(pair.second) : unit;
    const float2 footprints = unit.within.span().xy * 0.5F / unit.half_extent;
    const float seen = noise_visibility(metal::max(footprints.x, footprints.y));
    const auto merged = [&] {
        const float open = tessellation == material_tessellation_cell && !arched ? layout.openness(unit.setback) : unit.open;
        const Dual<2> mean = -sqrt(unit.edge.slope_energy().without_unresolved_variance()) * metal::sin(metal::asin(1.0F - 2.0F * open) / 3.0F);
        return mix(mean, unit.edge, seen) + hidden(unit.edge, 1.0F, seen);
    };
    const Dual<2> outline = joined && seen < 1.0F ? merged() : unit.edge;
    const Dual<2> beside = max(unit.edge, 0.0F);
    const Dual<2> gap = joined ? beside + max(neighbor.edge, 0.0F) : Dual<2>();
    const Dual<2> toward = gap.value > 0.0F ? min(beside / gap, 0.5F) : Dual<2>();
    const Dual<2> bed = held.height + (joined ? mix(unit.face, neighbor.face, toward) : unit.face);

    const Unit_damage damage = edge.breaks.lost(pair.first.corner.distance(), unit_coverage(outline), unit.stock, unit.key);
    const auto upright = [&](const float2 heading) {
        const float2 turned = rotation(angle) * heading;
        return float3(turned.x, -turned.y, 0.0F);
    };
    const float3 datum(origin.x, -origin.y, 0.0F);
    const Surface_unit record{
        .own = unit.identity(),
        .neighbor = joined ? neighbor.identity() : Unit_identity{},
        .within = unit.within * float3(1.0F, -1.0F, 1.0F),
        .half_extent = float3(unit.solid, 0.0F),
        .center = datum + upright(unit.center),
        .along = upright(unit.along),
        .neighbor_center = datum + upright(neighbor.center),
        .neighbor_half_extent = float3(neighbor.solid, 0.0F),
        .neighbor_along = upright(neighbor.along),
        .period = grid.period,
        .projection = unit.projection,
        .sawn = uint(unit.sawn),
        .broken = damage.wear,
        .break_depth = damage.loss,
        .opening = opening.aperture
    };
    return {
        held.with<&Surface_state::stock,
                &Surface_state::period,
                &Surface_state::edge,
                &Surface_state::bed,
                &Surface_state::gap,
                &Surface_state::gap_depth,
                &Surface_state::element,
                &Surface_state::part,
                &Surface_state::wear,
                &Surface_state::corner,
                &Surface_state::unit>(
                unit.stock, float2(0.0F), outline, bed, gap, depth, unit.key, unit.part, damage.wear.value, with<&Surface_corner::visibility>(pair.first.corner, joined ? seen : 1.0F), record)
            .raised(unit.face + edge.fall(outline, depth) - damage.loss),
        unit.within,
        unit.half_extent,
        unit.center,
        grid.period,
        opening.aperture,
        damage.wear
    };
}

inline auto material_units::laid(const Surface_state held) const -> Laid_unit { return laid(held, Unit_distortion{}); }

static inline auto pierced(const Surface_state unit, const float solid = 1.0F) -> Surface_state {
    return unit.with<&Surface_state::surface>(with<&metal_surface_properties::opacity>(unit.surface, unit.surface.opacity * coverage(-unit.unit.opening).value * solid));
}

inline auto material_units::operator()(const Surface_state held) const -> Surface_state {
    const Laid_unit unit = laid(held);
    return unit.clipped(unit.state);
}

#endif
