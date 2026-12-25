#pragma once

#include "../composition.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_cell_corners = 32, material_cell_units = 16, material_unit_divisions = 32, material_ashlar_divisions = 4, material_unit_window = 16 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_tessellation : uint32_t { material_tessellation_cell, material_tessellation_ashlar, material_tessellation_fan } material_tessellation;

typedef struct material_cell {
    packed_float3 corners MEANING("Corners of each unit in turn, in modules from x toward y, then the bulge of the side leaving that corner: tangent of a quarter of its arc")[material_cell_corners];
    uint8_t sides MEANING("Corners each unit takes in turn, 2 spanning a rectangle and 0 for no unit")[material_cell_units];
    float pitch MEANING("Modules along x after which a unit repeats by itself, as in courses of their own width, 0 to repeat with the cell")[material_cell_units];
    packed_float3 repeat MEANING("Modules along x after which the cell repeats, then the step along x and y to its next row");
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
    float drift PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Standard deviation of a whole course from its line") USUAL(0.0F, 0.01F);
    float span PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between departures of a course") USUAL(0.5F, 3.0F);
#ifdef __METAL_VERSION__
    auto posed(const uint4 words, const float2 slack) const -> struct Unit_pose;
#endif
} material_tolerance;

typedef struct material_breaks {
    float share PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of an edge that broke away") USUAL(0.0F, 0.5F);
    float size PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Diameter of the largest break") USUAL(0.004F, 0.04F);
    float slope PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Depth of a break over its radius") USUAL(0.2F, 0.6F);
    float jag PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of a broken face over the depth of its break") USUAL(0.1F, 0.4F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Height each halving keeps on a broken face") USUAL(0.5F, 0.7F);
    uint32_t halvings PARAMETER(parameter_unit_one, 0, 6, "Halvings from the largest break to the smallest, each size taking an equal share");
#ifdef __METAL_VERSION__
    auto lost(const Dual<2> edge, const float2 toward, const Surface_location stock, const uint key) const -> Dual<2>;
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

typedef struct material_joint_section {
    simd_float2 width PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Width between units beside each other and between units above each other") USUAL(0.0F, 0.02F);
    float recess PARAMETER(parameter_unit_meter, -0.02F, 0.2F, "Depth of the joint behind the faces it meets, overfilled below 0") USUAL(0.0F, 0.01F);
    float hollow PARAMETER(parameter_unit_meter, -0.05F, 0.05F, "Further depth at the middle, a bead below 0") USUAL(-0.005F, 0.005F);
    float fullness PARAMETER(parameter_unit_one, 0.1F, 64.0F, "Exponent of the hollow: 1 a V, 2 round, more flatter");
    float splay PARAMETER(parameter_unit_meter, -0.05F, 0.05F, "Fall from the side it sheds toward to the other, struck below 0") USUAL(-0.006F, 0.006F);
    float shed PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the joint sheds water toward");
    float missing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the joint its filling fell out of") USUAL(0.0F, 0.1F);
    float cavity PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Depth left where it fell out") USUAL(0.005F, 0.03F);
    float feather PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Slope at which the filling thins over a unit's face, less smearing it further") USUAL(0.2F, 4.0F);
#ifdef __METAL_VERSION__
    auto deepest() const -> float;

    auto level(const Dual<2> across, const float2 normal) const -> Dual<2>;
#endif
} material_joint_section;

typedef struct ROLE(finish, 1.0F) material_units {
    material_cell cell;
    simd_float2 module PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Size of one module, a unit with its joint");
    simd_float2 origin PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Place of the first module");
    simd_float2 scatter PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Departure of corners the units share, in modules, neighbors staying joined");
    simd_float2 lap PARAMETER(parameter_unit_radian, -0.5F, 0.5F, "Slope every unit leans at, each lying on the next");
    simd_float4 cut PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Size of the raw block units are cut from, 0 leaving each where it lies");
    material_tolerance tolerance;
    material_edge_section edge;
    material_joint_section joint;
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the whole layout, which then repeats by no tile");
    uint32_t turns PARAMETER(parameter_unit_one, 0, 4, "Ways a unit fits its place, each as likely");
    uint32_t divisions PARAMETER(parameter_unit_one, 0, material_unit_divisions, "Halvings of a block of random ashlar, 4 at most, or rings of setts in a fan");
    material_tessellation tessellation;
    uint32_t seed MEANING("Draw of the units");
#ifdef __METAL_VERSION__
    auto laid(const Surface_state held) const -> struct Laid_unit;

    auto extent(const float2 period) const -> float2;

    auto fitted(const float2 period) const -> float2;
#endif
    STAGE
} material_units;

// --- [PRESETS] -------------------------------------------------------------------------

// --- [COURSED]

PRESET material_cell material_cell_running = {.corners = {{0.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}}, .sides = {2U}, .repeat = {1.0F, 0.5F, 1.0F}};
PRESET material_cell material_cell_third = {.corners = {{0.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}}, .sides = {2U}, .repeat = {1.0F, 1.0F / 3.0F, 1.0F}};
PRESET material_cell material_cell_stack = {.corners = {{0.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}}, .sides = {2U}, .repeat = {1.0F, 0.0F, 1.0F}};
PRESET material_cell material_cell_header = {.corners = {{0.0F, 0.0F, 0.0F}, {0.5F, 1.0F, 0.0F}}, .sides = {2U}, .repeat = {0.5F, 0.25F, 1.0F}};
PRESET material_cell material_cell_soldier = {.corners = {{0.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}, {0.0F, 1.0F, 0.0F}, {1.0F / 3.0F, 4.0F, 0.0F}, {1.0F / 3.0F, 1.0F, 0.0F}, {2.0F / 3.0F, 4.0F, 0.0F}, {2.0F / 3.0F, 1.0F, 0.0F}, {1.0F, 4.0F, 0.0F}}, .sides = {2U, 2U, 2U, 2U}, .repeat = {1.0F, 0.5F, 4.0F}};
PRESET material_cell material_cell_flemish = {.corners = {{0.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}, {1.0F, 0.0F, 0.0F}, {1.5F, 1.0F, 0.0F}}, .sides = {2U, 2U}, .repeat = {1.5F, 0.75F, 1.0F}};
PRESET material_cell material_cell_monk = {.corners = {{0.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}, {1.0F, 0.0F, 0.0F}, {2.0F, 1.0F, 0.0F}, {2.0F, 0.0F, 0.0F}, {2.5F, 1.0F, 0.0F}}, .sides = {2U, 2U, 2U}, .repeat = {2.5F, 1.25F, 1.0F}};
PRESET material_cell material_cell_sussex = {.corners = {{0.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}, {1.0F, 0.0F, 0.0F}, {2.0F, 1.0F, 0.0F}, {2.0F, 0.0F, 0.0F}, {3.0F, 1.0F, 0.0F}, {3.0F, 0.0F, 0.0F}, {3.5F, 1.0F, 0.0F}}, .sides = {2U, 2U, 2U, 2U}, .repeat = {3.5F, 1.75F, 1.0F}};
PRESET material_cell material_cell_english = {.corners = {{0.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}, {-0.25F, 1.0F, 0.0F}, {0.25F, 2.0F, 0.0F}, {0.25F, 1.0F, 0.0F}, {0.75F, 2.0F, 0.0F}}, .sides = {2U, 2U, 2U}, .repeat = {1.0F, 0.0F, 2.0F}};
PRESET material_cell material_cell_dutch = {.corners = {{0.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}, {-0.25F, 1.0F, 0.0F}, {0.25F, 2.0F, 0.0F}, {0.25F, 1.0F, 0.0F}, {0.75F, 2.0F, 0.0F}}, .sides = {2U, 2U, 2U}, .repeat = {1.0F, 0.5F, 2.0F}};
PRESET material_cell material_cell_garden = {.corners = {{0.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}, {0.5F, 1.0F, 0.0F}, {1.5F, 2.0F, 0.0F}, {0.0F, 2.0F, 0.0F}, {1.0F, 3.0F, 0.0F}, {-0.25F, 3.0F, 0.0F}, {0.25F, 4.0F, 0.0F}, {0.25F, 3.0F, 0.0F}, {0.75F, 4.0F, 0.0F}}, .sides = {2U, 2U, 2U, 2U, 2U}, .repeat = {1.0F, 0.0F, 4.0F}};
PRESET material_cell material_cell_common = {.corners = {{0.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}, {0.5F, 1.0F, 0.0F}, {1.5F, 2.0F, 0.0F}, {0.0F, 2.0F, 0.0F}, {1.0F, 3.0F, 0.0F}, {0.5F, 3.0F, 0.0F}, {1.5F, 4.0F, 0.0F}, {0.0F, 4.0F, 0.0F}, {1.0F, 5.0F, 0.0F}, {-0.25F, 5.0F, 0.0F}, {0.25F, 6.0F, 0.0F}, {0.25F, 5.0F, 0.0F}, {0.75F, 6.0F, 0.0F}}, .sides = {2U, 2U, 2U, 2U, 2U, 2U, 2U}, .repeat = {1.0F, 0.0F, 6.0F}};

// --- [WOVEN]

PRESET material_cell material_cell_herringbone = {.corners = {{0.0F, 0.0F, 0.0F}, {2.0F, 1.0F, 0.0F}, {2.0F, 0.0F, 0.0F}, {3.0F, 2.0F, 0.0F}}, .sides = {2U, 2U}, .repeat = {4.0F, -1.0F, 1.0F}};
PRESET material_cell material_cell_basket = {.corners = {{0.0F, 0.0F, 0.0F}, {2.0F, 1.0F, 0.0F}, {0.0F, 1.0F, 0.0F}, {2.0F, 2.0F, 0.0F}, {2.0F, 0.0F, 0.0F}, {3.0F, 2.0F, 0.0F}, {3.0F, 0.0F, 0.0F}, {4.0F, 2.0F, 0.0F}}, .sides = {2U, 2U, 2U, 2U}, .repeat = {4.0F, 2.0F, 2.0F}};
PRESET material_cell material_cell_pinwheel = {.corners = {{0.0F, 0.0F, 0.0F}, {2.0F, 1.0F, 0.0F}, {2.0F, 0.0F, 0.0F}, {3.0F, 2.0F, 0.0F}, {1.0F, 2.0F, 0.0F}, {3.0F, 3.0F, 0.0F}, {0.0F, 1.0F, 0.0F}, {1.0F, 3.0F, 0.0F}, {1.0F, 1.0F, 0.0F}, {2.0F, 2.0F, 0.0F}}, .sides = {2U, 2U, 2U, 2U, 2U}, .repeat = {3.0F, 0.0F, 3.0F}};
PRESET material_cell material_cell_versailles = {.corners = {{0.0F, 0.0F, 0.0F}, {1.0F, 2.0F, 0.0F}, {1.0F, 0.0F, 0.0F}, {2.0F, 2.0F, 0.0F}, {2.0F, 0.0F, 0.0F}, {4.0F, 2.0F, 0.0F}, {4.0F, 0.0F, 0.0F}, {6.0F, 2.0F, 0.0F}, {12.0F, 0.0F, 0.0F}, {15.0F, 3.0F, 0.0F}, {15.0F, 0.0F, 0.0F}, {18.0F, 2.0F, 0.0F}}, .sides = {2U, 2U, 2U, 2U, 2U, 2U}, .repeat = {27.0F, 21.0F, 1.0F}};

// --- [POLYGONAL]

PRESET material_cell material_cell_chevron = {.corners = {{0.0F, 0.0F, 0.0F}, {2.0F, 2.0F, 0.0F}, {2.0F, 3.0F, 0.0F}, {0.0F, 1.0F, 0.0F}, {2.0F, 2.0F, 0.0F}, {4.0F, 0.0F, 0.0F}, {4.0F, 1.0F, 0.0F}, {2.0F, 3.0F, 0.0F}}, .sides = {4U, 4U}, .repeat = {4.0F, 0.0F, 1.0F}};
PRESET material_cell material_cell_hexagon = {.corners = {{0.0F, 0.0F, 0.0F}, {0.5F, -0.25F, 0.0F}, {1.0F, 0.0F, 0.0F}, {1.0F, 0.75F, 0.0F}, {0.5F, 1.0F, 0.0F}, {0.0F, 0.75F, 0.0F}}, .sides = {6U}, .repeat = {1.0F, 0.5F, 1.0F}};
PRESET material_cell material_cell_rubble = {.corners = {{0.0F, 0.0F, 0.0F}, {0.5F, 0.0F, 0.0F}, {1.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}, {0.5F, 1.0F, 0.0F}, {0.0F, 1.0F, 0.0F}}, .sides = {6U}, .repeat = {1.0F, 0.5F, 1.0F}};
PRESET material_cell material_cell_octagon = {.corners = {{0.29289322F, 0.0F, 0.0F}, {0.70710678F, 0.0F, 0.0F}, {1.0F, 0.29289322F, 0.0F}, {1.0F, 0.70710678F, 0.0F}, {0.70710678F, 1.0F, 0.0F}, {0.29289322F, 1.0F, 0.0F}, {0.0F, 0.70710678F, 0.0F}, {0.0F, 0.29289322F, 0.0F}, {1.0F, -0.29289322F, 0.0F}, {1.29289322F, 0.0F, 0.0F}, {1.0F, 0.29289322F, 0.0F}, {0.70710678F, 0.0F, 0.0F}}, .sides = {8U, 4U}, .repeat = {1.0F, 0.0F, 1.0F}};
PRESET material_cell material_cell_scale = {.corners = {{0.0F, 0.0F, -0.41421356F}, {0.5F, -0.5F, -0.41421356F}, {1.0F, 0.0F, 0.41421356F}, {0.5F, 0.5F, 0.41421356F}}, .sides = {4U}, .repeat = {1.0F, 0.5F, 0.5F}};

// --- [JOINTS]

PRESET material_joint_section material_joint_flush = {.width = {0.01F, 0.01F}, .fullness = 2.0F, .shed = 1.5708F, .feather = 1.0F};
PRESET material_joint_section material_joint_concave = {.width = {0.01F, 0.01F}, .recess = 0.001F, .hollow = 0.003F, .fullness = 2.0F, .feather = 2.0F};
PRESET material_joint_section material_joint_vee = {.width = {0.01F, 0.01F}, .recess = 0.001F, .hollow = 0.004F, .fullness = 1.0F, .feather = 2.0F};
PRESET material_joint_section material_joint_raked = {.width = {0.01F, 0.01F}, .recess = 0.01F, .fullness = 2.0F, .feather = 4.0F};
PRESET material_joint_section material_joint_weathered = {.width = {0.01F, 0.01F}, .fullness = 2.0F, .splay = 0.005F, .shed = 1.5708F, .feather = 2.0F};
PRESET material_joint_section material_joint_struck = {.width = {0.01F, 0.01F}, .fullness = 2.0F, .splay = -0.005F, .shed = 1.5708F, .feather = 2.0F};
PRESET material_joint_section material_joint_beaded = {.width = {0.012F, 0.012F}, .recess = 0.005F, .hollow = -0.004F, .fullness = 2.0F, .feather = 4.0F};
PRESET material_joint_section material_joint_open = {.width = {0.005F, 0.005F}, .recess = 0.02F, .fullness = 2.0F, .feather = 64.0F};
PRESET material_joint_section material_joint_lapped = {.fullness = 2.0F, .feather = 64.0F};

// --- [EDGES]

PRESET material_edge_section material_edge_square = {.fullness = 2.0F};
PRESET material_edge_section material_edge_eased = {.width = 0.002F, .depth = 0.002F, .fullness = 2.0F, .corner = 0.001F};
PRESET material_edge_section material_edge_chamfered = {.width = 0.004F, .depth = 0.004F, .fullness = 1.0F};
PRESET material_edge_section material_edge_tumbled = {.breaks = {.share = 0.5F, .size = 0.03F, .slope = 0.35F, .jag = 0.25F, .raggedness = 0.6F, .halvings = 3U}, .width = 0.012F, .depth = 0.008F, .fullness = 2.0F, .corner = 0.01F};
PRESET material_edge_section material_edge_split = {.breaks = {.share = 0.9F, .size = 0.09F, .slope = 0.4F, .jag = 0.25F, .raggedness = 0.55F, .halvings = 2U}, .width = 0.02F, .depth = 0.015F, .fullness = 1.4F, .corner = 0.003F};

#ifdef __METAL_VERSION__

#include "../../shading/fields.h"
#include "../../shading/strewing.h"
#include "../structure/relief.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Unit_side {
    float reach = INFINITY;
    Dual<2> line = -INFINITY;
    float2 normal = float2(0.0F);
    bool beyond = false;
    uint index = 0U;
};

struct Unit_contour {
    Unit_side first;
    Unit_side second;
    float3 last;
    bool inside;

    template <typename Inset, typename Radius>
    auto outline(const uint count, const Inset inset, const Radius radius) const -> Dual<2>;
};

struct Unit_pose {
    uint4 words;
    float4 cut;
    float2 shift;
    float2 growth;
    float2 lean;
    float proud;
    metal::float2x2 turned;
};

struct Unit {
    Dual<2> edge = INFINITY;
    Dual<2> face;
    float2 normal;
    float2 toward;
    float2 local;
    float2 half_extent;
    Surface_location stock;
    uint key;
};

struct Unit_pair {
    Unit first;
    Unit second;

    auto met(const Unit next) const -> Unit_pair { return next.edge.value < first.edge.value ? Unit_pair{next, first} : next.edge.value < second.edge.value ? Unit_pair{first, next} : *this; }
};

struct Laid_unit {
    Surface_state state;
    float2 local;
    float2 half_extent;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OUTLINES]

static inline auto unit_side(const float3 from, const float2 to, const float2 at, const float2 dx, const float2 dy, const uint index) -> Unit_side {
    const float2 chord = to - from.xy;
    const float2 offset = at - from.xy;
    const float span = metal::length(chord);
    const float2 heading = chord / span;
    const float2 facing(heading.y, -heading.x);
    const float bulge = from.z;
    const auto sided = [&](const float reach, const float level, const float2 normal, const float bend, const bool beyond) {
        const float2 turn(metal::dot(float2(-normal.y, normal.x), dx), metal::dot(float2(-normal.y, normal.x), dy));
        return Unit_side{reach, Dual<2>(level, float2(metal::dot(normal, dx), metal::dot(normal, dy)), Dual<2>::outer(turn, turn * bend)), normal, beyond, index};
    };
    const auto straight = [&] {
        const float2 nearest = offset - heading * metal::clamp(metal::dot(offset, heading), 0.0F, span);
        return sided(metal::length(nearest), metal::dot(offset, facing), facing, 0.0F, false);
    };
    const auto arced = [&] {
        const float side = metal::copysign(1.0F, bulge);
        const float squared = bulge * bulge;
        const float radius = span * (1.0F + squared) / (4.0F * metal::abs(bulge));
        const float2 spoke = offset - 0.5F * chord + facing * (span * (1.0F - squared) / (4.0F * bulge));
        const float distance = metal::max(metal::length(spoke), FLT_MIN);
        const float2 outward = spoke / distance;
        const bool facing_arc = metal::dot(outward, facing) * side * (1.0F + squared) >= 1.0F - squared;
        const float reach = facing_arc ? metal::abs(distance - radius) : metal::min(metal::length(offset), metal::length(at - to));
        return sided(reach, side * (distance - radius), side * outward, side / distance, distance < radius && metal::dot(offset, facing) * side > 0.0F);
    };
    return span > 0.0F ? bulge == 0.0F ? straight() : arced() : Unit_side{};
}

template <typename Corner>
static inline auto unit_contour(const Corner corner, const uint count, const Surface_location at) -> Unit_contour {
    const float2 place = at.point.xy;
    return fold(Steps<material_cell_corners>(count), Unit_contour{{}, {}, corner(count - 1U), false}, [&](const uint index, const Unit_contour held) {
        const float3 next = corner(index);
        const float3 last = held.last;
        const Unit_side side = unit_side(last, next.xy, place, at.dx.xy, at.dy.xy, index);
        const bool crossed = (last.y > place.y) != (next.y > place.y) && place.x < last.x + (place.y - last.y) * (next.x - last.x) / (next.y - last.y);
        const bool nearest = side.reach < held.first.reach;
        return Unit_contour{nearest ? side : held.first, nearest ? held.first : side.reach < held.second.reach ? side : held.second, next, (held.inside != crossed) != side.beyond};
    });
}

template <typename Inset, typename Radius>
inline auto Unit_contour::outline(const uint count, const Inset inset, const Radius radius) const -> Dual<2> {
    const Dual<2> nearer = first.line + inset(first);
    const auto plain = [&] {
        const float side = inside ? -1.0F : 1.0F;
        return first.line.mapped(inset(first) + side * first.reach, side * metal::copysign(1.0F, first.line.value));
    };
    const float ahead = (first.index + 1U) % count == second.index ? 1.0F : (second.index + 1U) % count == first.index ? -1.0F : 0.0F;
    const auto cornered = [&] {
        const Dual<2> farther = second.line + inset(second);
        const float round = radius(ahead > 0.0F ? first.index : second.index);
        return metal::min(nearer.value, farther.value) > -round ? length(nearer + round, farther + round) - round : max(nearer, farther);
    };
    return ahead * wedge(first.normal, second.normal) > 0.0F ? cornered() : plain();
}

// --- [SECTIONS]

inline auto material_edge_section::fall(const Dual<2> across, const float below) const -> Dual<2> {
    return swept([this, below](const float at) { return at > 0.0F ? -depth - below : at > -width ? -depth * rounded(1.0F + at / width, fullness) : 0.0F; }, across);
}

inline auto material_joint_section::deepest() const -> float { return metal::max(recess, 0.0F) + metal::abs(hollow) + metal::abs(splay) + (missing > 0.0F ? cavity : 0.0F); }

inline auto material_joint_section::level(const Dual<2> across, const float2 normal) const -> Dual<2> {
    const float facing = metal::dot(normal, bearing(shed));
    const Dual<2> hollowed = swept([this](const float share) { return -hollow * (1.0F - metal::powr(1.0F - metal::saturate(share), fullness)); }, across);
    return hollowed - recess - 0.5F * (metal::abs(splay) + splay * facing * (1.0F - across));
}

inline auto material_breaks::lost(const Dual<2> edge, const float2 toward, const Surface_location stock, const uint key) const -> Dual<2> {
    constexpr float least = 0.5F;
    const Dual<2> jagged = ruggedness(stock, size, raggedness, branch(key, 1U)) * jag;
    const auto bitten = [&](const Dual<2> held, const Strewn<2> bite) {
        const float middle = edge.value - metal::dot(toward, bite.local.value()) * bite.radius;
        return middle > -least * bite.radius ? max(held, (1.0F - dot(bite.local, bite.local) + jagged) * (slope * bite.radius)) : held;
    };
    const auto deeper = [](const Dual<2> held, const Dual<2> drawn, const Strewn_level level) { return max(held, drawn * level.seen); };
    return strewn<2>({.share = share, .size = size, .least = least, .levels = halvings + 1U}, stock, branch(key, 2U), Dual<2>(), bitten, deeper);
}

// --- [PLACEMENT]

inline auto material_tolerance::posed(const uint4 words, const float2 slack) const -> Unit_pose {
    const uint4 further = pcg(words);
    const float4 set = normal_quantile(unit_draws(words));
    const float4 leant = normal_quantile(unit_draws(further));
    return {words, unit_draws(pcg(further)), metal::clamp(set.xy * shift, -slack, slack), 0.5F * set.zw * size, leant.yz * tilt, leant.w * thickness, rotation(leant.x * turn)};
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
    return tolerance.drift > 0.0F ? moved() : at;
}

static inline auto turned_by(const metal::float2x2 frame, const Surface_location at) -> Surface_location {
    const auto turn = [&](const float3 step) { return float3(frame * step.xy, step.z); };
    return {turn(at.point), turn(at.dx), turn(at.dy)};
}

struct Unit_layout {
    static constexpr constant float steps = 48.0F;
    material_units units;
    float2 module;
    float2 extent;
    Surface_location at;
    float margin;

    // --- [ADDRESSES]

    static auto wrapped(const int2 index, const int2 count) -> int2 {
        const int2 rest = index % metal::max(count, 1);
        return metal::select(index, metal::select(rest, rest + count, rest < 0), count > 0);
    }

    auto homed(const float2 middle) const -> float2 {
        const float2 size = extent * module;
        return metal::select(middle, middle - size * metal::floor((middle + 0.5F * module / steps) / metal::max(size, FLT_MIN)), size > 0.0F);
    }

    auto departed(const float2 place) const -> float2 {
        const int2 address = wrapped(int2(metal::rint(place * steps)), int2(metal::rint(extent * steps)));
        return (place + units.scatter * (2.0F * unit_draws(int4(address, 1, 0), units.seed).xy - 1.0F)) * module;
    }

    // --- [CANDIDATES]

    auto near(const float2 middle, const float2 half_extent) const -> bool { return metal::all(metal::abs(at.point.xy - middle) <= half_extent + margin); }

    template <typename Step>
    static auto crossed(const float2 range, const Unit_pair held, const Step step) -> Unit_pair {
        const float first = metal::ceil(range.x);
        return fold(Steps<material_unit_window>(metal::floor(range.y) - first + 1.0F), held, [&](const uint index, const Unit_pair state) { return step(int(first) + int(index), state); });
    }

    template <typename Corner>
    auto met(const Unit_pair held, const int4 cell, const Corner corner, const uint count, const float2 middle, const float2 half_extent, const float2 axis, const Unit_side cover = {}) const -> Unit_pair {
        const auto evaluated = [&] {
            const material_tolerance tolerance = units.tolerance;
            const Unit_pose pose = tolerance.posed(hashed(cell, units.seed), 0.5F * units.joint.width);
            const metal::float2x2 back = metal::transpose(pose.turned);
            const Surface_location local = turned_by(back, {float3(at.point.xy - middle - pose.shift, at.point.z), at.dx, at.dy});
            const Unit_contour contour = unit_contour(corner, count, {local.point + float3(middle, 0.0F), local.dx, local.dy});
            const auto inset = [&](const Unit_side side) { return 0.5F * metal::length(side.normal * units.joint.width) - metal::dot(metal::abs(side.normal), pose.growth); };
            const auto radius = [&](const uint meeting) { return metal::min(-units.edge.corner * metal::log(unit_draws(pcg(uint3(pose.words.xy, meeting))).x), metal::min(half_extent.x, half_extent.y)); };
            const Dual<2> edge = max(contour.outline(count, inset, radius), cover.line);
            const float2 normal = cover.line.value >= edge.value ? cover.normal : pose.turned * contour.first.normal;

            const metal::float2x2 seated = rotation(math_tau * metal::floor(pose.cut.w * float(units.turns)) / float(metal::max(units.turns, 1U))) * metal::transpose(rotation(axis));
            const Surface_location within = turned_by(seated, local);
            const Surface_location stock{within.point + float3(seated * homed(middle), 0.0F) + (pose.cut.xyz - 0.5F) * units.cut.xyz, within.dx, within.dy};
            const float2 lean = units.lap + pose.lean;
            const bool strays = tolerance.wander * tolerance.reach > 0.0F && edge.value > -margin - units.edge.width - units.edge.breaks.size;
            const auto strayed = [&] { return edge + ruggedness(stock, tolerance.reach, tolerance.raggedness, branch(pose.words.x, 3U)) * tolerance.wander; };
            return held.met({strays ? strayed() : edge,
                plane_axis(local, lean) + pose.proud,
                normal,
                seated * (back * normal),
                within.point.xy,
                metal::abs(seated[0]) * half_extent.x + metal::abs(seated[1]) * half_extent.y,
                stock,
                pose.words.x});
        };
        return near(middle, half_extent) && cover.line.value < margin ? evaluated() : held;
    }

    auto boxed(const Unit_pair held, const int4 cell, const float2 low, const float2 high) const -> Unit_pair {
        const float2 size = high - low;
        const auto corner = [&](const uint index) { return float3(metal::select(low, high, bool2(((index + 1U) >> 1U) & 1U, index >> 1U)), 0.0F); };
        return met(held, cell, corner, 4U, 0.5F * (low + high), 0.5F * size, size.x >= size.y ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F));
    }

    // --- [CELL]

    auto listed(const Unit_pair before, const uint index, const uint first, const uint count) const -> Unit_pair {
        const auto corner = [&](const uint next) { return float3(units.cell.corners[metal::min(first + next, uint(material_cell_corners) - 1U)]); };
        const float4 box = fold(Steps<material_cell_corners>(count), float4(INFINITY, INFINITY, -INFINITY, -INFINITY), [&](const uint next, const float4 held) {
            const float2 place = corner(next).xy;
            return float4(metal::min(held.xy, place), metal::max(held.zw, place));
        });
        const float3 repeat = float3(units.cell.repeat);
        const bool own = units.cell.pitch[index] > 0.0F;
        const float asked = own ? units.cell.pitch[index] : repeat.x;
        const float pitch = extent.x > 0.0F ? extent.x / metal::max(metal::rint(extent.x / asked), 1.0F) : asked;
        const float shift = own ? 0.0F : repeat.y;
        const int2 rows(int(metal::rint(extent.x / pitch)), int(metal::rint(extent.y / repeat.z)));
        const float2 middle = 0.5F * (box.xy + box.zw);
        const float2 half_extent = 0.5F * (box.zw - box.xy) + units.scatter;
        const float2 reach = half_extent + margin / module;
        const float2 offset = at.point.xy / module - middle;
        return crossed((offset.y + float2(-reach.y, reach.y)) / repeat.z, before, [&](const int line, const Unit_pair above) {
            const float along = offset.x - float(line) * shift;
            const int home = wrapped(int2(0, line), rows).y;
            return crossed((along + float2(-reach.x, reach.x)) / pitch, above, [&](const int column, const Unit_pair held) {
                const float2 step(float(column) * pitch + float(line) * shift, float(line) * repeat.z);
                const float2 center = middle + step;
                const int4 name(wrapped(int2(column + int(metal::rint(float(line - home) * shift / pitch)), line), rows), int(index), 0);
                const auto spanned = [&] {
                    const float2 low = corner(0U).xy + step;
                    const float2 high = corner(1U).xy + step;
                    return boxed(held, name, float2(departed(float2(low.x, center.y)).x, departed(float2(center.x, low.y)).y), float2(departed(float2(high.x, center.y)).x, departed(float2(center.x, high.y)).y));
                };
                const auto outlined = [&] {
                    const auto placed_corner = [&](const uint next) { return float3(departed(corner(next).xy + step), corner(next).z); };
                    return met(held, name, placed_corner, count, center * module, half_extent * module, safe_normalize((corner(1U).xy - corner(0U).xy) * module));
                };
                return count == 2U ? spanned() : outlined();
            });
        });
    }

    auto repeated() const -> Unit_pair {
        struct Listed {
            Unit_pair met;
            uint first;
        };

        return fold(Steps<material_cell_units>(), Listed{{}, 0U}, [&](const uint index, const Listed held) {
            const uint count = metal::min(uint(units.cell.sides[index]), uint(material_cell_corners) - held.first);
            return Listed{count > 1U ? listed(held.met, index, held.first, count) : held.met, held.first + count};
        }, [](const Listed held) { return held.first < uint(material_cell_corners); }).met;
    }

    // --- [ASHLAR]

    auto ashlar() const -> Unit_pair {
        struct Part {
            float4 box;
            bool whole;
        };

        const Steps<material_ashlar_divisions> halvings(units.divisions);
        const int2 base = int2(metal::floor(at.point.xy / module));
        return fold(Steps<9U>(), Unit_pair{}, [&](const uint index, const Unit_pair before) {
            const int2 cell = base + int2(int(index % 3U), int(index / 3U)) - 1;
            const int2 name = wrapped(cell, int2(extent));
            const int odd = (cell.x + cell.y) & 1;
            const auto crossing = [&](const int x, const int y) { return departed(float2(cell + int2(x, y))); };
            const float4 block(crossing(0, 1 - odd).x, crossing(odd, 0).y, crossing(1, odd).x, crossing(1 - odd, 1).y);
            const auto leaf = [&](const uint path, const Unit_pair held) {
                const Part part = fold(halvings, Part{block, true}, [&](const uint level, const Part parent) {
                    const uint node = (1U << level) + (path & ((1U << level) - 1U));
                    const bool beyond = ((path >> level) & 1U) != 0U;
                    const float2 size = parent.box.zw - parent.box.xy;
                    const float2 draw = unit_draws(int4(name, int(node), 2), units.seed).xy;
                    const bool2 across(size.x >= size.y, size.x < size.y);
                    const bool split = draw.x < 1.0F - safe_div(metal::min(size.x, size.y), metal::max(size.x, size.y));
                    const float2 cut = parent.box.xy + size * (0.5F + 0.5F * units.scatter * (2.0F * draw.y - 1.0F));
                    const float4 half_box = beyond ? float4(metal::select(parent.box.xy, cut, across), parent.box.zw) : float4(parent.box.xy, metal::select(parent.box.zw, cut, across));
                    return split ? Part{half_box, parent.whole} : Part{parent.box, parent.whole && !beyond};
                });
                return part.whole ? boxed(held, int4(name, int(path), 3), part.box.xy, part.box.zw) : held;
            };
            return near(0.5F * (block.xy + block.zw), 0.5F * (block.zw - block.xy)) ? fold(Steps<(1U << uint(material_ashlar_divisions))>(1U << halvings.count), before, leaf) : before;
        });
    }

    // --- [FAN]

    auto fan() const -> Unit_pair {
        const float2 pitch(module.x, 0.5F * module.y);
        const float radius = metal::max(0.5F * pitch.x, pitch.y);
        const float ring = 2.0F * radius / float(metal::max(units.divisions, 1U));
        const float2 place = at.point.xy;
        const auto center = [&](const int line, const int column) { return float2(float(column) + 0.5F * float(line & 1), float(line)) * pitch; };
        const auto nearest_column = [&](const int line) { return int(metal::rint(place.x / pitch.x - 0.5F * float(line & 1))); };
        const auto rimmed = [&](const int line, const float sign) {
            const float2 spoke = place - center(line, nearest_column(line));
            const float distance = metal::max(metal::length(spoke), FLT_MIN);
            const float2 outward = sign * spoke / distance;
            return Unit_side{0.0F, Dual<2>(sign * (distance - radius) + 0.5F * metal::length(outward * units.joint.width), float2(metal::dot(outward, at.dx.xy), metal::dot(outward, at.dy.xy))), outward, false, 0U};
        };
        const auto outer = [](const Unit_side one, const Unit_side other) { return one.line.value > other.line.value ? one : other; };
        return crossed((place.y + float2(-radius - margin, radius + margin)) / pitch.y, Unit_pair{}, [&](const int line, const Unit_pair before) {
            const Unit_side rim = outer(rimmed(line, 1.0F), outer(rimmed(line + 1, -1.0F), rimmed(line + 2, -1.0F)));
            const int column = nearest_column(line);
            const float2 tip = center(line, column) + float2(0.0F, radius);
            const float2 spoke = place - tip;
            const float distance = metal::length(spoke) / ring;
            const float turn = metal::fract(metal::precise::atan2(spoke.y, spoke.x) / math_tau);
            const auto course = [&](const uint next, const Unit_pair held) {
                const int level = int(distance) + int(next) * (metal::fract(distance) < 0.5F ? -1 : 1);
                const int count = int(metal::rint(math_tau * (float(level) + 0.5F)));
                const int4 name(wrapped(int2(column, line), int2(extent) * int2(1, 2)), level, 4);
                const float along = metal::fract(turn - unit_draws(name, units.seed).x) * float(count);
                const float bulge = metal::tan(0.25F * math_tau / float(count));
                const auto sett = [&](const uint step, const Unit_pair state) {
                    const int index = int(metal::floor(along)) + int(step) * (metal::fract(along) < 0.5F ? -1 : 1);
                    const auto heading = [&](const float share) { return bearing(math_tau * (turn + (float(index) + share - along) / float(count))); };
                    const auto corner = [&](const uint next_corner) {
                        const bool far = next_corner < 2U;
                        const bool later = next_corner == 1U || next_corner == 2U;
                        return float3(tip + heading(float(later)) * (ring * (float(level) + float(far))), next_corner == 0U ? bulge : next_corner == 2U ? -bulge : 0.0F);
                    };
                    const float2 middle = heading(0.5F);
                    return met(state, int4(name.xy, level, 5 + (index + count) % count), corner, 4U, tip + middle * (ring * (float(level) + 0.5F)), ring, float2(-middle.y, middle.x), rim);
                };
                return level >= 0 ? fold(Steps<2U>(), held, sett) : held;
            };
            return rim.line.value < margin ? fold(Steps<2U>(), before, course) : before;
        });
    }

    auto nearest() const -> Unit_pair { return units.tessellation == material_tessellation_ashlar ? ashlar() : units.tessellation == material_tessellation_fan ? fan() : repeated(); }
};

// --- [LAYING]

inline auto material_units::extent(const float2 period) const -> float2 {
    constexpr uint longest = 64U;
    const float step = safe_div(cell.repeat[1], cell.repeat[0]);
    const auto open = [&](const uint rows) { return metal::abs(float(rows) * step - metal::rint(float(rows) * step)) * float(longest) >= 1.0F; };
    const uint rows = fold(Steps<longest>(), 1U, [](const uint, const uint held) { return held + 1U; }, open);
    const float2 block = tessellation == material_tessellation_cell ? float2(cell.repeat[0], float(rows) * cell.repeat[2]) : float2(tessellation == material_tessellation_ashlar ? 2.0F : 1.0F);
    return angle == 0.0F ? metal::select(float2(0.0F), metal::max(metal::rint(period / (module * block)), 1.0F) * block, period > 0.0F) : float2(0.0F);
}

inline auto material_units::fitted(const float2 period) const -> float2 {
    const float2 modules = extent(period);
    return metal::select(module, period / metal::max(modules, FLT_MIN), modules > 0.0F);
}

inline auto material_units::laid(const Surface_state held) const -> Laid_unit {
    const Surface_location place{held.site.point - float3(origin, 0.0F), held.site.dx, held.site.dy};
    const Surface_location at = swayed(tolerance, angle == 0.0F ? held.period : float2(0.0F), seed, turned_by(metal::transpose(rotation(angle)), place));
    const float widest = metal::max(joint.width.x, joint.width.y);
    const float margin = widest + farthest_deviation * (metal::length(tolerance.shift) + metal::length(tolerance.size) + tolerance.wander) + metal::max(at.span().x, at.span().y);
    const Unit_pair pair = Unit_layout{*this, fitted(held.period), extent(held.period), at, margin}.nearest();
    const Unit unit = pair.first;
    const Unit neighbor = pair.second;

    const bool joined = metal::isfinite(neighbor.edge.value);
    const float half_pixel = 0.5F * metal::length(unit.edge.slope);
    const Dual<2> outline = joined ? unit.edge + min(neighbor.edge - half_pixel, 0.0F) : unit.edge;
    const Dual<2> outside = max(unit.edge, 0.0F);
    const Dual<2> gap = outside + max(neighbor.edge, 0.0F);
    const Dual<2> across = joined && gap.value > 0.0F ? min(outside / gap, 0.5F) * 2.0F : Dual<2>();

    const bool breaking = edge.breaks.share * edge.breaks.size > 0.0F && outline.value > -edge.breaks.size - 2.0F * half_pixel;
    const Dual<2> loss = breaking ? edge.breaks.lost(outline, unit.toward, unit.stock, unit.key) : Dual<2>();
    const Dual<2> relief = unit.face + edge.fall(outline, joint.deepest() + tolerance.thickness) - loss;

    const auto fallen = [&] { return saturate((ruggedness(at, farthest_deviation * widest, edge.breaks.raggedness, branch(seed, 1U)) - normal_quantile(1.0F - joint.missing)) * farthest_deviation) * joint.cavity; };
    const Dual<2> face = joined ? mix(unit.face, neighbor.face, across * 0.5F) : unit.face;
    const Dual<2> bed = held.height + face + joint.level(across, unit.normal) + min(outline, 0.0F) * joint.feather;
    const Dual<2> hole = joint.missing * widest > 0.0F ? fallen() : Dual<2>();
    const float worn = loss.value > 0.0F ? coverage(-loss).value : 0.0F;
    return {held.with<&Surface_state::stock, &Surface_state::period, &Surface_state::edge, &Surface_state::bed, &Surface_state::element, &Surface_state::wear>(unit.stock, float2(0.0F), outline, bed - hole, unit.key, worn).raised(relief),
        unit.local,
        unit.half_extent};
}

inline auto material_units::operator()(const Surface_state held) const -> Surface_state { return laid(held).state; }

// --- [FILLING]

static inline auto bedded(const Surface_state unit) -> Surface_state {
    return unit.with<&Surface_state::stock, &Surface_state::height, &Surface_state::coat, &Surface_state::edge, &Surface_state::wear>(unit.site, unit.bed, unit.bed, -unit.edge, 0.0F);
}

static inline auto pointed(const Surface_state unit, const Surface_state filling) -> Surface_state { return blended(unit, filling, max(coverage(unit.coat - filling.coat), coverage(-unit.edge))); }

#endif
