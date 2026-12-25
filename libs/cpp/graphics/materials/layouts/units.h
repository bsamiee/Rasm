#pragma once

#include "../composition.h"
#include "../../shading/primitives.h"
#include "../stage.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_cell_corners = 32, material_cell_units = 16, material_unit_divisions = 32, material_ashlar_divisions = 4, material_unit_window = 16, material_unit_visits = 64 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_tessellation : uint32_t { material_tessellation_cell, material_tessellation_ashlar, material_tessellation_fan } material_tessellation;

typedef struct material_cell_corner {
    packed_float4 reach PARAMETER(parameter_unit_one, -64.0F, 64.0F, "Place of the corner: lengths and heights of a unit across, then lengths and heights up");
    float bulge PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Bulge of the side that leaves it: tangent of a quarter of its arc, 0 straight");
} material_cell_corner;

typedef struct material_cell_part {
    uint32_t sides PARAMETER(parameter_unit_one, 0, material_cell_corners, "Corners the unit takes in turn, 2 spanning a rectangle and 0 for no unit");
    packed_float2 pitch PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Lengths and heights across after which the unit repeats by itself, as in courses of their own width, 0 to repeat with the cell");
    uint32_t kind PARAMETER(parameter_unit_one, 0, 3, "Kind of unit it is, for stages that treat headers, dots or every other tile differently");
} material_cell_part;

typedef struct material_cell {
    material_cell_corner corners MEANING("Corners of each unit in turn, from x toward y")[material_cell_corners];
    material_cell_part parts MEANING("Units of the cell")[material_cell_units];
    packed_float4 along PARAMETER(parameter_unit_one, -64.0F, 64.0F, "First step after which the cell repeats, in the terms of the corners");
    packed_float4 up PARAMETER(parameter_unit_one, -64.0F, 64.0F, "Second step after which the cell repeats");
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
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Height each halving keeps on a broken face") USUAL(0.5F, 0.6F);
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

typedef struct material_crown {
    simd_float2 rise PARAMETER(parameter_unit_meter, -0.5F, 0.5F, "Rise of the middle of a unit over its sides, across its length and across its height, a trough below 0") USUAL(0.0F, 0.08F);
    float fullness PARAMETER(parameter_unit_one, 1.0F, 64.0F, "Exponent of that section: 1 a ridge, 2 round, more flatter") USUAL(1.5F, 6.0F);
    float share PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Width of a roll over the distance to the next, less leaving flats between");
    uint32_t rolls PARAMETER(parameter_unit_one, 0, 64, "Rolls side by side across the length of a unit, 0 for a flat face");
#ifdef __METAL_VERSION__
    auto raised(const Surface_location within, const float2 half_extent) const -> Dual<2>;
#endif
} material_crown;

typedef struct ROLE(finish, 1.0F) material_units {
    simd_float2 size PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Length and height of a unit, or of one step in a pattern of many sizes");
    simd_float2 joint PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Width of the gap between units beside each other and between units above each other") USUAL(0.0F, 0.02F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth of that gap where nothing fills it") USUAL(0.002F, 0.05F);
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the whole layout, which then repeats by no tile");
    material_cell cell MEANING("Pattern the units are laid in");
    simd_float2 scatter PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Departure of corners the units share, in lengths and heights, neighbors staying joined");
    material_tolerance tolerance;
    material_edge_section edge;
    material_crown crown MEANING("Shape of a face between its edges");
    simd_float2 lap PARAMETER(parameter_unit_radian, -0.5F, 0.5F, "Slope every unit leans at, each lying on the next");
    simd_float2 origin PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Place of the first unit");
    packed_float3 cut PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Size of the raw block units are cut from, 0 leaving each where it lies");
    uint32_t turns PARAMETER(parameter_unit_one, 0, 4, "Ways a unit fits its place, each as likely");
    uint32_t divisions PARAMETER(parameter_unit_one, 0, material_unit_divisions, "Halvings of a block of random ashlar, 4 at most, or rings of setts in a fan");
    material_tessellation tessellation;
    uint32_t seed MEANING("Draw of the units");
#ifdef __METAL_VERSION__
    auto laid(const Surface_state held) const -> struct Laid_unit;

    auto module(const float2 period) const -> struct Unit_module;
#endif
    STAGE
} material_units;

// --- [PRESETS] -------------------------------------------------------------------------

// --- [COURSED]

PRESET material_cell material_cell_running = {.corners = {{.reach = {0.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 1.0F}}}, .parts = {{.sides = 2U}}, .along = {1.0F, 0.0F, 0.0F, 0.0F}, .up = {0.5F, 0.0F, 0.0F, 1.0F}};
PRESET material_cell material_cell_third = {.corners = {{.reach = {0.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 1.0F}}}, .parts = {{.sides = 2U}}, .along = {1.0F, 0.0F, 0.0F, 0.0F}, .up = {1.0F / 3.0F, 0.0F, 0.0F, 1.0F}};
PRESET material_cell material_cell_stack = {.corners = {{.reach = {0.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 1.0F}}}, .parts = {{.sides = 2U}}, .along = {1.0F, 0.0F, 0.0F, 0.0F}, .up = {0.0F, 0.0F, 0.0F, 1.0F}};
PRESET material_cell material_cell_checker = {.corners = {{.reach = {0.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 1.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {2.0F, 0.0F, 0.0F, 1.0F}}}, .parts = {{.sides = 2U}, {.sides = 2U, .kind = 1U}}, .along = {2.0F, 0.0F, 0.0F, 0.0F}, .up = {1.0F, 0.0F, 0.0F, 1.0F}};
PRESET material_cell material_cell_header = {.corners = {{.reach = {0.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {0.5F, 0.0F, 0.0F, 1.0F}}}, .parts = {{.sides = 2U}}, .along = {0.5F, 0.0F, 0.0F, 0.0F}, .up = {0.25F, 0.0F, 0.0F, 1.0F}};
PRESET material_cell material_cell_soldier = {.corners = {{.reach = {0.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 1.0F}}, {.reach = {0.0F, 0.0F, 0.0F, 1.0F}}, {.reach = {0.0F, 1.0F, 1.0F, 1.0F}}}, .parts = {{.sides = 2U, .pitch = {1.0F, 0.0F}}, {.sides = 2U, .pitch = {0.0F, 1.0F}}}, .along = {1.0F, 0.0F, 0.0F, 0.0F}, .up = {0.0F, 0.0F, 1.0F, 1.0F}};
PRESET material_cell material_cell_flemish = {.corners = {{.reach = {0.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 1.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.5F, 0.0F, 0.0F, 1.0F}}}, .parts = {{.sides = 2U}, {.sides = 2U, .kind = 1U}}, .along = {1.5F, 0.0F, 0.0F, 0.0F}, .up = {0.75F, 0.0F, 0.0F, 1.0F}};
PRESET material_cell material_cell_monk = {.corners = {{.reach = {0.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 1.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {2.0F, 0.0F, 0.0F, 1.0F}}, {.reach = {2.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {2.5F, 0.0F, 0.0F, 1.0F}}}, .parts = {{.sides = 2U}, {.sides = 2U}, {.sides = 2U, .kind = 1U}}, .along = {2.5F, 0.0F, 0.0F, 0.0F}, .up = {1.25F, 0.0F, 0.0F, 1.0F}};
PRESET material_cell material_cell_sussex = {.corners = {{.reach = {0.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 1.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {2.0F, 0.0F, 0.0F, 1.0F}}, {.reach = {2.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {3.0F, 0.0F, 0.0F, 1.0F}}, {.reach = {3.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {3.5F, 0.0F, 0.0F, 1.0F}}}, .parts = {{.sides = 2U}, {.sides = 2U}, {.sides = 2U}, {.sides = 2U, .kind = 1U}}, .along = {3.5F, 0.0F, 0.0F, 0.0F}, .up = {1.75F, 0.0F, 0.0F, 1.0F}};
PRESET material_cell material_cell_english = {.corners = {{.reach = {0.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 1.0F}}, {.reach = {-0.25F, 0.0F, 0.0F, 1.0F}}, {.reach = {0.25F, 0.0F, 0.0F, 2.0F}}, {.reach = {0.25F, 0.0F, 0.0F, 1.0F}}, {.reach = {0.75F, 0.0F, 0.0F, 2.0F}}}, .parts = {{.sides = 2U}, {.sides = 2U, .kind = 1U}, {.sides = 2U, .kind = 1U}}, .along = {1.0F, 0.0F, 0.0F, 0.0F}, .up = {0.0F, 0.0F, 0.0F, 2.0F}};
PRESET material_cell material_cell_dutch = {.corners = {{.reach = {0.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 1.0F}}, {.reach = {-0.25F, 0.0F, 0.0F, 1.0F}}, {.reach = {0.25F, 0.0F, 0.0F, 2.0F}}, {.reach = {0.25F, 0.0F, 0.0F, 1.0F}}, {.reach = {0.75F, 0.0F, 0.0F, 2.0F}}}, .parts = {{.sides = 2U}, {.sides = 2U, .kind = 1U}, {.sides = 2U, .kind = 1U}}, .along = {1.0F, 0.0F, 0.0F, 0.0F}, .up = {0.5F, 0.0F, 0.0F, 2.0F}};
PRESET material_cell material_cell_garden = {.corners = {{.reach = {0.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 1.0F}}, {.reach = {0.5F, 0.0F, 0.0F, 1.0F}}, {.reach = {1.5F, 0.0F, 0.0F, 2.0F}}, {.reach = {0.0F, 0.0F, 0.0F, 2.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 3.0F}}, {.reach = {-0.25F, 0.0F, 0.0F, 3.0F}}, {.reach = {0.25F, 0.0F, 0.0F, 4.0F}}, {.reach = {0.25F, 0.0F, 0.0F, 3.0F}}, {.reach = {0.75F, 0.0F, 0.0F, 4.0F}}}, .parts = {{.sides = 2U}, {.sides = 2U}, {.sides = 2U}, {.sides = 2U, .kind = 1U}, {.sides = 2U, .kind = 1U}}, .along = {1.0F, 0.0F, 0.0F, 0.0F}, .up = {0.0F, 0.0F, 0.0F, 4.0F}};
PRESET material_cell material_cell_common = {.corners = {{.reach = {0.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 1.0F}}, {.reach = {0.5F, 0.0F, 0.0F, 1.0F}}, {.reach = {1.5F, 0.0F, 0.0F, 2.0F}}, {.reach = {0.0F, 0.0F, 0.0F, 2.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 3.0F}}, {.reach = {0.5F, 0.0F, 0.0F, 3.0F}}, {.reach = {1.5F, 0.0F, 0.0F, 4.0F}}, {.reach = {0.0F, 0.0F, 0.0F, 4.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 5.0F}}, {.reach = {-0.25F, 0.0F, 0.0F, 5.0F}}, {.reach = {0.25F, 0.0F, 0.0F, 6.0F}}, {.reach = {0.25F, 0.0F, 0.0F, 5.0F}}, {.reach = {0.75F, 0.0F, 0.0F, 6.0F}}}, .parts = {{.sides = 2U}, {.sides = 2U}, {.sides = 2U}, {.sides = 2U}, {.sides = 2U}, {.sides = 2U, .kind = 1U}, {.sides = 2U, .kind = 1U}}, .along = {1.0F, 0.0F, 0.0F, 0.0F}, .up = {0.0F, 0.0F, 0.0F, 6.0F}};

// --- [WOVEN]

PRESET material_cell material_cell_herringbone = {.corners = {{.reach = {0.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 1.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 1.0F, 1.0F, 0.0F}}}, .parts = {{.sides = 2U}, {.sides = 2U}}, .along = {0.0F, -1.0F, 0.0F, 1.0F}, .up = {1.0F, 1.0F, 1.0F, -1.0F}};
PRESET material_cell material_cell_basket = {.corners = {{.reach = {0.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 1.0F}}, {.reach = {0.0F, 0.0F, 0.0F, 1.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 2.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 1.0F, 1.0F, 0.0F}}, {.reach = {1.0F, 1.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 2.0F, 1.0F, 0.0F}}}, .parts = {{.sides = 2U}, {.sides = 2U}, {.sides = 2U}, {.sides = 2U}}, .along = {1.0F, 2.0F, 0.0F, 0.0F}, .up = {1.0F, 0.0F, 1.0F, 0.0F}, .ratio = 2.0F};
PRESET material_cell material_cell_triple_basket = {.corners = {{.reach = {0.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 1.0F}}, {.reach = {0.0F, 0.0F, 0.0F, 1.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 2.0F}}, {.reach = {0.0F, 0.0F, 0.0F, 2.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 3.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 1.0F, 1.0F, 0.0F}}, {.reach = {1.0F, 1.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 2.0F, 1.0F, 0.0F}}, {.reach = {1.0F, 2.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 3.0F, 1.0F, 0.0F}}}, .parts = {{.sides = 2U}, {.sides = 2U}, {.sides = 2U}, {.sides = 2U}, {.sides = 2U}, {.sides = 2U}}, .along = {1.0F, 3.0F, 0.0F, 0.0F}, .up = {1.0F, 0.0F, 1.0F, 0.0F}, .ratio = 3.0F};
PRESET material_cell material_cell_pinwheel = {.corners = {{.reach = {0.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 1.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 1.0F, 1.0F, 0.0F}}, {.reach = {0.0F, 1.0F, 1.0F, 0.0F}}, {.reach = {1.0F, 1.0F, 1.0F, 1.0F}}, {.reach = {0.0F, 0.0F, 0.0F, 1.0F}}, {.reach = {0.0F, 1.0F, 1.0F, 1.0F}}, {.reach = {0.0F, 1.0F, 0.0F, 1.0F}}, {.reach = {1.0F, 0.0F, 1.0F, 0.0F}}}, .parts = {{.sides = 2U}, {.sides = 2U}, {.sides = 2U}, {.sides = 2U}, {.sides = 2U}}, .along = {1.0F, 1.0F, 0.0F, 0.0F}, .up = {0.0F, 0.0F, 1.0F, 1.0F}};
PRESET material_cell material_cell_versailles = {.corners = {{.reach = {0.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 2.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {2.0F, 0.0F, 0.0F, 2.0F}}, {.reach = {2.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {4.0F, 0.0F, 0.0F, 2.0F}}, {.reach = {4.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {6.0F, 0.0F, 0.0F, 2.0F}}, {.reach = {12.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {15.0F, 0.0F, 0.0F, 3.0F}}, {.reach = {15.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {18.0F, 0.0F, 0.0F, 2.0F}}}, .parts = {{.sides = 2U}, {.sides = 2U}, {.sides = 2U}, {.sides = 2U}, {.sides = 2U}, {.sides = 2U}}, .along = {27.0F, 0.0F, 0.0F, 0.0F}, .up = {21.0F, 0.0F, 0.0F, 1.0F}};

// --- [POLYGONAL]

PRESET material_cell material_cell_chevron = {.corners = {{.reach = {0.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 1.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 1.0F, 1.0F}}, {.reach = {0.0F, 0.0F, 0.0F, 1.0F}}, {.reach = {1.0F, 0.0F, 1.0F, 0.0F}}, {.reach = {2.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {2.0F, 0.0F, 0.0F, 1.0F}}, {.reach = {1.0F, 0.0F, 1.0F, 1.0F}}}, .parts = {{.sides = 4U}, {.sides = 4U}}, .along = {2.0F, 0.0F, 0.0F, 0.0F}, .up = {0.0F, 0.0F, 0.0F, 1.0F}};
PRESET material_cell material_cell_hexagon = {.corners = {{.reach = {0.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {0.5F, 0.0F, 0.0F, -0.25F}}, {.reach = {1.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 0.75F}}, {.reach = {0.5F, 0.0F, 0.0F, 1.0F}}, {.reach = {0.0F, 0.0F, 0.0F, 0.75F}}}, .parts = {{.sides = 6U}}, .along = {1.0F, 0.0F, 0.0F, 0.0F}, .up = {0.5F, 0.0F, 0.0F, 1.0F}};
PRESET material_cell material_cell_rubble = {.corners = {{.reach = {0.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {0.5F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 1.0F}}, {.reach = {0.5F, 0.0F, 0.0F, 1.0F}}, {.reach = {0.0F, 0.0F, 0.0F, 1.0F}}}, .parts = {{.sides = 6U}}, .along = {1.0F, 0.0F, 0.0F, 0.0F}, .up = {0.5F, 0.0F, 0.0F, 1.0F}};
PRESET material_cell material_cell_octagon = {.corners = {{.reach = {0.29289322F, 0.0F, 0.0F, 0.0F}}, {.reach = {0.70710678F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 0.29289322F}}, {.reach = {1.0F, 0.0F, 0.0F, 0.70710678F}}, {.reach = {0.70710678F, 0.0F, 0.0F, 1.0F}}, {.reach = {0.29289322F, 0.0F, 0.0F, 1.0F}}, {.reach = {0.0F, 0.0F, 0.0F, 0.70710678F}}, {.reach = {0.0F, 0.0F, 0.0F, 0.29289322F}}, {.reach = {1.0F, 0.0F, 0.0F, -0.29289322F}}, {.reach = {1.29289322F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 0.29289322F}}, {.reach = {0.70710678F, 0.0F, 0.0F, 0.0F}}}, .parts = {{.sides = 8U}, {.sides = 4U, .kind = 1U}}, .along = {1.0F, 0.0F, 0.0F, 0.0F}, .up = {0.0F, 0.0F, 0.0F, 1.0F}};
PRESET material_cell material_cell_scale = {.corners = {{.reach = {0.0F, 0.0F, 0.0F, 0.0F}, .bulge = -0.41421356F}, {.reach = {0.5F, 0.0F, 0.0F, -0.5F}, .bulge = -0.41421356F}, {.reach = {1.0F, 0.0F, 0.0F, 0.0F}, .bulge = 0.41421356F}, {.reach = {0.5F, 0.0F, 0.0F, 0.5F}, .bulge = 0.41421356F}}, .parts = {{.sides = 4U}}, .along = {1.0F, 0.0F, 0.0F, 0.0F}, .up = {0.5F, 0.0F, 0.0F, 0.5F}};

PRESET material_cell material_cell_fishscale = {.corners = {{.reach = {0.0F, 0.0F, 0.0F, 0.0F}, .bulge = -0.41421356F}, {.reach = {0.5F, 0.0F, -0.5F, 0.0F}, .bulge = -0.41421356F}, {.reach = {1.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, -0.5F, 1.0F}, .bulge = 0.41421356F}, {.reach = {0.5F, 0.0F, 0.0F, 1.0F}, .bulge = 0.41421356F}, {.reach = {0.0F, 0.0F, -0.5F, 1.0F}}}, .parts = {{.sides = 6U}}, .along = {1.0F, 0.0F, 0.0F, 0.0F}, .up = {0.5F, 0.0F, 0.0F, 1.0F}};
PRESET material_cell material_cell_penny = {.corners = {{.reach = {0.0F, 0.0F, 0.5F, 0.0F}, .bulge = 0.41421356F}, {.reach = {0.5F, 0.0F, 0.0F, 0.0F}, .bulge = 0.41421356F}, {.reach = {1.0F, 0.0F, 0.5F, 0.0F}, .bulge = 0.41421356F}, {.reach = {0.5F, 0.0F, 1.0F, 0.0F}, .bulge = 0.41421356F}}, .parts = {{.sides = 4U}}, .along = {1.0F, 0.0F, 0.0F, 0.0F}, .up = {0.5F, 0.0F, 0.8660254F, 0.0F}};
PRESET material_cell material_cell_penny_dotted = {.corners = {{.reach = {0.0F, 0.0F, 0.5F, 0.0F}, .bulge = 0.41421356F}, {.reach = {0.5F, 0.0F, 0.0F, 0.0F}, .bulge = 0.41421356F}, {.reach = {1.0F, 0.0F, 0.5F, 0.0F}, .bulge = 0.41421356F}, {.reach = {0.5F, 0.0F, 1.0F, 0.0F}, .bulge = 0.41421356F}, {.reach = {1.0F, 0.0F, 0.5F, 0.0F}, .bulge = 0.41421356F}, {.reach = {1.5F, 0.0F, 0.0F, 0.0F}, .bulge = 0.41421356F}, {.reach = {2.0F, 0.0F, 0.5F, 0.0F}, .bulge = 0.41421356F}, {.reach = {1.5F, 0.0F, 1.0F, 0.0F}, .bulge = 0.41421356F}, {.reach = {0.5F, 0.0F, 1.3660254F, 0.0F}, .bulge = 0.41421356F}, {.reach = {1.0F, 0.0F, 0.8660254F, 0.0F}, .bulge = 0.41421356F}, {.reach = {1.5F, 0.0F, 1.3660254F, 0.0F}, .bulge = 0.41421356F}, {.reach = {1.0F, 0.0F, 1.8660254F, 0.0F}, .bulge = 0.41421356F}, {.reach = {1.5F, 0.0F, 1.3660254F, 0.0F}, .bulge = 0.41421356F}, {.reach = {2.0F, 0.0F, 0.8660254F, 0.0F}, .bulge = 0.41421356F}, {.reach = {2.5F, 0.0F, 1.3660254F, 0.0F}, .bulge = 0.41421356F}, {.reach = {2.0F, 0.0F, 1.8660254F, 0.0F}, .bulge = 0.41421356F}}, .parts = {{.sides = 4U, .kind = 1U}, {.sides = 4U}, {.sides = 4U}, {.sides = 4U}}, .along = {2.0F, 0.0F, 0.0F, 0.0F}, .up = {1.0F, 0.0F, 1.7320508F, 0.0F}};
PRESET material_cell material_cell_roundel = {.corners = {{.reach = {-0.2909F, 0.0F, 0.0F, 0.0F}, .bulge = 0.41421356F}, {.reach = {0.0F, 0.0F, -0.2909F, 0.0F}, .bulge = 0.41421356F}, {.reach = {0.2909F, 0.0F, 0.0F, 0.0F}, .bulge = 0.41421356F}, {.reach = {0.0F, 0.0F, 0.2909F, 0.0F}, .bulge = 0.41421356F}, {.reach = {0.7943F, 0.0F, 0.2057F, 0.0F}}, {.reach = {0.7057F, 0.0F, 0.2943F, 0.0F}, .bulge = -0.41421356F}, {.reach = {0.2943F, 0.0F, 0.2943F, 0.0F}}, {.reach = {0.2057F, 0.0F, 0.2057F, 0.0F}, .bulge = -0.41421356F}, {.reach = {0.2057F, 0.0F, -0.2057F, 0.0F}}, {.reach = {0.2943F, 0.0F, -0.2943F, 0.0F}, .bulge = -0.41421356F}, {.reach = {0.7057F, 0.0F, -0.2943F, 0.0F}}, {.reach = {0.7943F, 0.0F, -0.2057F, 0.0F}, .bulge = -0.41421356F}}, .parts = {{.sides = 4U}, {.sides = 8U, .kind = 1U}}, .along = {1.0F, 0.0F, 0.0F, 0.0F}, .up = {0.5F, 0.0F, 0.5F, 0.0F}};

// --- [CROWNS]

PRESET material_crown material_crown_cobble = {.rise = {0.014F, 0.012F}, .fullness = 2.6F, .share = 1.0F, .rolls = 1U};
PRESET material_crown material_crown_barrel = {.rise = {0.06F, 0.0F}, .fullness = 2.0F, .share = 1.0F, .rolls = 1U};
PRESET material_crown material_crown_pantile = {.rise = {0.035F, 0.0F}, .fullness = 1.8F, .share = 0.75F, .rolls = 1U};
PRESET material_crown material_crown_ribbed = {.rise = {0.012F, 0.0F}, .fullness = 2.5F, .share = 0.2F, .rolls = 4U};
PRESET material_crown material_crown_combed = {.rise = {-0.0025F, 0.0F}, .fullness = 2.0F, .share = 0.3F, .rolls = 20U};

// --- [EDGES]

PRESET material_edge_section material_edge_square = {.fullness = 2.0F};
PRESET material_edge_section material_edge_eased = {.width = 0.002F, .depth = 0.002F, .fullness = 2.0F, .corner = 0.001F};
PRESET material_edge_section material_edge_chamfered = {.width = 0.004F, .depth = 0.004F, .fullness = 1.0F};
PRESET material_edge_section material_edge_tumbled = {.breaks = {.share = 0.5F, .size = 0.03F, .slope = 0.35F, .jag = 0.25F, .raggedness = 0.6F, .halvings = 3U}, .width = 0.012F, .depth = 0.008F, .fullness = 2.0F, .corner = 0.01F};
PRESET material_edge_section material_edge_split = {.breaks = {.share = 0.9F, .size = 0.09F, .slope = 0.4F, .jag = 0.25F, .raggedness = 0.55F, .halvings = 2U}, .width = 0.02F, .depth = 0.015F, .fullness = 1.4F, .corner = 0.003F};

// --- [LAYOUTS]

PRESET material_units material_units_wallpaper = {.size = {0.5299F, 20.0F}, .joint = {0.0001F, 0.0F}, .depth = 0.0002F, .cell = material_cell_stack, .edge = material_edge_square, .cut = {0.0F, 4.0F, 0.0F}, .seed = 27U};
PRESET material_units material_units_cobbles = {
    .size = {0.13F, 0.105F}, .joint = {0.024F, 0.022F}, .depth = 0.03F, .cell = material_cell_running, .scatter = {0.2F, 0.08F},
    .tolerance = {.shift = {0.004F, 0.004F}, .size = {0.008F, 0.008F}, .tilt = {0.035F, 0.035F}, .turn = 0.03F, .thickness = 0.0045F, .wander = 0.002F, .reach = 0.06F, .raggedness = 0.5F, .drift = 0.008F, .span = 1.0F},
    .edge = {.breaks = {.share = 0.2F, .size = 0.03F, .slope = 0.3F, .jag = 0.2F, .raggedness = 0.55F, .halvings = 2U}, .width = 0.02F, .depth = 0.011F, .fullness = 2.0F, .corner = 0.018F},
    .crown = material_crown_cobble, .cut = {4.0F, 4.0F, 4.0F}, .turns = 2U, .seed = 21U};
PRESET material_units material_units_barrel_tiles = {
    .size = {0.163F, 0.36F}, .joint = {0.003F, 0.0F}, .depth = 0.015F, .cell = material_cell_stack, .scatter = {0.02F, 0.03F},
    .tolerance = {.shift = {0.004F, 0.008F}, .size = {0.004F, 0.0F}, .tilt = {0.02F, 0.012F}, .turn = 0.015F, .thickness = 0.004F, .wander = 0.0006F, .reach = 0.05F, .raggedness = 0.5F, .drift = 0.006F, .span = 1.5F},
    .edge = {.breaks = {.share = 0.06F, .size = 0.02F, .slope = 0.3F, .jag = 0.2F, .raggedness = 0.55F, .halvings = 2U}, .width = 0.003F, .depth = 0.003F, .fullness = 2.0F, .corner = 0.004F},
    .crown = material_crown_barrel, .lap = {0.0F, 0.055F}, .cut = {1.0F, 1.0F, 1.0F}, .seed = 22U};
PRESET material_units material_units_pantiles = {
    .size = {0.21F, 0.34F}, .joint = {0.002F, 0.0F}, .depth = 0.012F, .cell = material_cell_stack,
    .tolerance = {.shift = {0.002F, 0.004F}, .tilt = {0.01F, 0.01F}, .turn = 0.006F, .thickness = 0.002F, .wander = 0.0005F, .reach = 0.05F, .raggedness = 0.5F, .drift = 0.004F, .span = 1.5F},
    .edge = {.breaks = {.share = 0.08F, .size = 0.02F, .slope = 0.3F, .jag = 0.2F, .raggedness = 0.55F, .halvings = 2U}, .width = 0.003F, .depth = 0.003F, .fullness = 2.0F, .corner = 0.004F},
    .crown = material_crown_pantile, .lap = {0.0F, 0.05F}, .cut = {1.0F, 1.0F, 1.0F}, .seed = 23U};
PRESET material_units material_units_plain_tiles = {
    .size = {0.166F, 0.334F}, .joint = {0.002F, 0.0F}, .depth = 0.01F, .cell = material_cell_stack, .scatter = {0.03F, 0.0F},
    .tolerance = {.shift = {0.001F, 0.002F}, .tilt = {0.012F, 0.006F}, .turn = 0.004F, .thickness = 0.0012F, .wander = 0.0005F, .reach = 0.05F, .raggedness = 0.5F, .drift = 0.002F, .span = 1.5F},
    .edge = material_edge_eased, .lap = {0.0F, 0.045F}, .cut = {1.0F, 1.0F, 1.0F}, .seed = 24U};
PRESET material_units material_units_slates = {
    .size = {0.215F, 0.32F}, .joint = {0.003F, 0.0F}, .depth = 0.006F, .cell = material_cell_scale, .scatter = {0.03F, 0.03F},
    .tolerance = {.shift = {0.002F, 0.004F}, .tilt = {0.012F, 0.01F}, .turn = 0.02F, .thickness = 0.0015F, .wander = 0.0015F, .reach = 0.04F, .raggedness = 0.6F, .drift = 0.003F, .span = 1.0F},
    .edge = {.breaks = {.share = 0.4F, .size = 0.02F, .slope = 0.2F, .jag = 0.3F, .raggedness = 0.55F, .halvings = 2U}, .width = 0.003F, .depth = 0.003F, .fullness = 1.3F, .corner = 0.002F},
    .lap = {0.0F, 0.035F}, .cut = {4.0F, 4.0F, 4.0F}, .seed = 25U};
PRESET material_units material_units_hexagon_pavers = {
    .size = {0.212F, 0.182F}, .joint = {0.008F, 0.008F}, .depth = 0.012F, .cell = material_cell_hexagon,
    .tolerance = {.shift = {0.001F, 0.001F}, .tilt = {0.008F, 0.008F}, .turn = 0.004F, .thickness = 0.0015F, .wander = 0.0006F, .reach = 0.04F, .raggedness = 0.55F, .drift = 0.002F, .span = 1.5F},
    .edge = {.breaks = {.share = 0.08F, .size = 0.012F, .slope = 0.35F, .jag = 0.25F, .raggedness = 0.55F, .halvings = 2U}, .width = 0.005F, .depth = 0.004F, .fullness = 1.3F, .corner = 0.002F},
    .cut = {4.0F, 4.0F, 4.0F}, .turns = 4U, .seed = 26U};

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

struct Unit {
    Dual<2> edge = FLT_MAX;
    Dual<2> face;
    float2 normal;
    float2 toward;
    float2 local;
    float2 half_extent;
    float open;
    Surface_location stock;
    uint key;
    uint part;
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

inline auto material_breaks::lost(const Dual<2> edge, const float2 toward, const Surface_location stock, const uint key) const -> Dual<2> {
    constexpr float least = 0.5F;
    const Dual<2> jagged = min(ruggedness(stock, size, raggedness, branch(key, 1U)) * jag, farthest_deviation * jag);
    const auto bitten = [&](const Dual<2> held, const Strewn<2> bite) {
        const float middle = edge.value - metal::dot(toward, bite.local.value()) * bite.radius;
        return middle > -least * bite.radius ? max(held, (1.0F - dot(bite.local, bite.local) + jagged) * (slope * bite.radius)) : held;
    };
    const auto deeper = [](const Dual<2> held, const Dual<2> drawn, const Strewn_level level) { return max(held, drawn * level.seen); };
    return strewn<2>({.share = share, .size = size, .least = least, .levels = halvings + 1U, .stray = metal::sqrt(1.0F + farthest_deviation * jag) - 1.0F}, stock, branch(key, 2U), Dual<2>(), bitten, deeper);
}

inline auto material_crown::raised(const Surface_location within, const float2 half_extent) const -> Dual<2> {
    const auto arched = [&](const float height, const Dual<2> across, const uint count) {
        const float step = metal::clamp(metal::floor(0.5F * (across.value + 1.0F) * float(count)), 0.0F, float(count - 1U));
        const Dual<2> local = across * float(count) - (2.0F * step + 1.0F - float(count));
        const float seen = noise_visibility(0.5F * metal::length(local.slope));
        const Dual<2> level = swept([&](const float at) { return height * (1.0F - metal::powr(metal::min(metal::abs(at) / share, 1.0F), fullness)); }, local);
        const float steepness = height * height * fullness * fullness / ((2.0F * fullness - 1.0F) * share);
        return mix(Dual<2>(height * share * fullness / (fullness + 1.0F)), level, seen) + hidden(local, steepness, seen);
    };
    const Dual<2> along = plane_axis(within, float2(1.0F, 0.0F)) * (1.0F / half_extent.x);
    const Dual<2> up = plane_axis(within, float2(0.0F, 1.0F)) * (1.0F / half_extent.y);
    return (rise.x != 0.0F ? arched(rise.x, along, rolls) : Dual<2>()) + (rise.y != 0.0F ? arched(rise.y, up, 1U) : Dual<2>());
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
    return tolerance.drift > 0.0F ? moved() : at;
}

static inline auto turned_by(const metal::float2x2 frame, const Surface_location at) -> Surface_location {
    const auto turn = [&](const float3 step) { return float3(frame * step.xy, step.z); };
    return {turn(at.point), turn(at.dx), turn(at.dy)};
}

struct Unit_layout {
    const material_units& units;
    Unit_module grid;
    Surface_location at;
    float margin;

    // --- [ADDRESSES]

    auto grain() const -> float { return metal::min(grid.pitch.x, grid.pitch.y) / 48.0F; }

    auto homed(const float2 place) const -> float2 { return metal::select(place, place - grid.period * metal::floor((place + 0.5F * grain()) / metal::max(grid.period, FLT_MIN)), grid.period > 0.0F); }

    auto address(const float2 place) const -> int2 {
        constexpr float aside = 0.37F;
        return int2(metal::rint(homed(place) / grain() + aside));
    }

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
            return {int(first), Steps<material_unit_window>(metal::floor(range.y) - first + 1.0F).count};
        }
    };

    template <typename Corner>
    auto met(const Unit_pair held, const int4 cell, const uint part, const Corner corner, const uint count, const float2 middle, const float2 half_extent, const float2 axis, const Unit_side cover = {}) const -> Unit_pair {
        const auto evaluated = [&] {
            const material_tolerance tolerance = units.tolerance;
            const Unit_pose pose = tolerance.posed(hashed(cell, units.seed), 0.5F * units.joint);
            const metal::float2x2 back = metal::transpose(pose.turned);
            const Surface_location local = turned_by(back, {float3(at.point.xy - middle - pose.shift, at.point.z), at.dx, at.dy});
            const Unit_contour contour = unit_contour(corner, count, {local.point + float3(middle, 0.0F), local.dx, local.dy});
            const auto inset = [&](const Unit_side side) { return 0.5F * metal::length(side.normal * units.joint) + metal::dot(metal::abs(side.normal * rotation(axis)), 0.5F * grid.spare) - metal::dot(metal::abs(side.normal), pose.growth); };
            const auto radius = [&](const uint meeting) { return metal::min(-units.edge.corner * metal::log(unit_draws(pcg(uint3(pose.words.xy, meeting))).x), metal::min(half_extent.x, half_extent.y)); };
            const Dual<2> edge = max(contour.outline(count, inset, radius), cover.line);
            const float2 normal = cover.line.value >= edge.value ? cover.normal : pose.turned * contour.first.normal;

            const metal::float2x2 framed = metal::transpose(rotation(axis));
            const metal::float2x2 seated = rotation(math_tau * metal::floor(pose.facing * float(units.turns)) / float(metal::max(units.turns, 1U))) * framed;
            const Surface_location within = turned_by(seated, local);
            const Surface_location stock{within.point + float3(seated * homed(middle), 0.0F) + (pose.slab - 0.5F) * float3(units.cut), within.dx, within.dy};
            const float2 lean = units.lap + pose.lean;
            const float2 taken = metal::saturate(1.0F - (units.joint + float2(metal::abs(rotation(axis)[0] * grid.spare.x) + metal::abs(rotation(axis)[1] * grid.spare.y))) / (2.0F * half_extent));
            const bool strays = tolerance.wander * tolerance.reach > 0.0F && edge.value > -margin - units.edge.width - units.edge.breaks.size;
            const auto crowned = [&] { return units.crown.raised(turned_by(framed, local), metal::abs(framed[0]) * half_extent.x + metal::abs(framed[1]) * half_extent.y); };
            const auto strayed = [&] { return edge + ruggedness(stock, tolerance.reach, tolerance.raggedness, branch(pose.words.x, 3U)) * tolerance.wander; };
            const auto seen = [&] {
                return held.met({strays ? strayed() : edge,
                    plane_axis(local, lean) + pose.proud + (units.crown.rolls > 0U ? crowned() : Dual<2>()),
                    normal,
                    seated * (back * normal),
                    within.point.xy,
                    metal::abs(seated[0]) * half_extent.x + metal::abs(seated[1]) * half_extent.y,
                    1.0F - taken.x * taken.y,
                    stock,
                    pose.words.x,
                    part});
            };
            return edge.value - farthest_deviation * tolerance.wander < held.second.edge.value ? seen() : held;
        };
        return near(middle, half_extent) && cover.line.value < margin ? evaluated() : held;
    }

    auto boxed(const Unit_pair held, const int4 cell, const uint part, const float2 low, const float2 high) const -> Unit_pair {
        const float2 size = high - low;
        const auto corner = [&](const uint index) { return float3(metal::select(low, high, bool2(((index + 1U) >> 1U) & 1U, index >> 1U)), 0.0F); };
        return met(held, cell, part, corner, 4U, 0.5F * (low + high), 0.5F * size, size.x >= size.y ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F));
    }

    // --- [CELL]

    static auto span(const float offset, const float step, const float reach) -> float2 {
        const float2 ends = (offset + float2(-reach, reach)) / step;
        return step == 0.0F ? float2(-INFINITY, INFINITY) : float2(metal::min(ends.x, ends.y), metal::max(ends.x, ends.y));
    }

    auto listed(const Unit_pair before, const uint index, const uint first, const uint count) const -> Unit_pair {
        const auto corner = [&](const uint next) { return grid.place(float4(units.cell.corners[first + next].reach)); };
        const float4 box = fold(Steps<material_cell_corners>(count), float4(INFINITY, INFINITY, -INFINITY, -INFINITY), [&](const uint next, const float4 held) { return float4(metal::min(held.xy, corner(next)), metal::max(held.zw, corner(next))); });
        const float own = grid.stretch.x * metal::dot(float2(units.cell.parts[index].pitch), grid.pitch);
        const float closed = grid.period.x > 0.0F && own > 0.0F ? grid.period.x / metal::max(metal::rint(grid.period.x / own), 1.0F) : own;
        const float2 up = grid.place(float4(units.cell.up));
        const metal::float2x2 step(own > 0.0F ? float2(closed, 0.0F) : grid.place(float4(units.cell.along)), own > 0.0F ? float2(0.0F, up.y) : up);
        const float2 middle = 0.5F * (box.xy + box.zw);
        const float2 half_extent = 0.5F * (box.zw - box.xy) + units.scatter * grid.pitch;
        const float2 reach = half_extent + margin;
        const float2 offset = at.point.xy - middle;
        const float turn = wedge(step[0], step[1]);
        const Run rows = Run::within(span(wedge(step[0], offset), turn, metal::dot(metal::abs(step[0].yx), reach)));
        struct Row {
            float2 from;
            int first;
            uint count;
        };

        const auto entered = [&](const uint next) {
            const float2 from = float(rows.first + int(next)) * step[1];
            const float2 across = span(offset.x - from.x, step[0].x, reach.x);
            const float2 along = span(offset.y - from.y, step[0].y, reach.y);
            const Run columns = Run::within(float2(metal::max(across.x, along.x), metal::min(across.y, along.y)));
            return Row{from, columns.first, columns.count};
        };
        return fold_groups(Steps<material_unit_visits>(), rows.count, before, entered, [&](const Row row, const uint next, const Unit_pair held) {
            const float2 moved = float(row.first + int(next)) * step[0] + row.from;
            const float2 center = middle + moved;
            const int4 name(address(center), int(index), 0);
            const auto spanned = [&] {
                const float2 low = corner(0U) + moved;
                const float2 high = corner(1U) + moved;
                return boxed(held, name, units.cell.parts[index].kind, float2(departed(float2(low.x, center.y)).x, departed(float2(center.x, low.y)).y), float2(departed(float2(high.x, center.y)).x, departed(float2(center.x, high.y)).y));
            };
            const auto outlined = [&] {
                const auto moved_corner = [&](const uint within) { return float3(departed(corner(within) + moved), units.cell.corners[first + within].bulge); };
                return met(held, name, units.cell.parts[index].kind, moved_corner, count, center, half_extent, safe_normalize(corner(1U) - corner(0U)));
            };
            return count == 2U ? spanned() : outlined();
        });
    }

    auto repeated() const -> Unit_pair {
        struct Listed {
            Unit_pair met;
            uint first;
        };

        return fold(Steps<material_cell_units>(), Listed{{}, 0U}, [&](const uint index, const Listed held) {
            const uint count = metal::min(units.cell.parts[index].sides, uint(material_cell_corners) - held.first);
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
        const float2 module = grid.pitch * grid.stretch;
        const int2 base = int2(metal::floor(at.point.xy / module));
        return fold(Steps<9U>(), Unit_pair{}, [&](const uint index, const Unit_pair before) {
            const int2 cell = base + int2(int(index % 3U), int(index / 3U)) - 1;
            const int2 name = address(float2(cell) * module);
            const int odd = (cell.x + cell.y) & 1;
            const auto crossing = [&](const int x, const int y) { return departed(float2(cell + int2(x, y)) * module); };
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
                return part.whole ? boxed(held, int4(name, int(path), 3), 0U, part.box.xy, part.box.zw) : held;
            };
            return near(0.5F * (block.xy + block.zw), 0.5F * (block.zw - block.xy)) ? fold(Steps<(1U << uint(material_ashlar_divisions))>(1U << halvings.count), before, leaf) : before;
        });
    }

    // --- [FAN]

    auto fan() const -> Unit_pair {
        const float2 pitch = grid.pitch * grid.stretch * float2(1.0F, 0.5F);
        const float radius = metal::max(0.5F * pitch.x, pitch.y);
        const float ring = 2.0F * radius / float(metal::max(units.divisions, 1U));
        const float2 place = at.point.xy;
        const auto center = [&](const int line, const int column) { return float2(float(column) + 0.5F * float(line & 1), float(line)) * pitch; };
        const auto nearest_column = [&](const int line) { return int(metal::rint(place.x / pitch.x - 0.5F * float(line & 1))); };
        const auto rimmed = [&](const int line, const float sign) {
            const float2 spoke = place - center(line, nearest_column(line));
            const float distance = metal::max(metal::length(spoke), FLT_MIN);
            const float2 outward = sign * spoke / distance;
            return Unit_side{0.0F, Dual<2>(sign * (distance - radius) + 0.5F * metal::length(outward * units.joint), float2(metal::dot(outward, at.dx.xy), metal::dot(outward, at.dy.xy))), outward, false, 0U};
        };
        const auto outer = [](const Unit_side one, const Unit_side other) { return one.line.value > other.line.value ? one : other; };
        const Run lines = Run::within((place.y + float2(-radius - margin, radius + margin)) / pitch.y);
        return fold(Steps<material_unit_window>(lines.count), Unit_pair{}, [&](const uint next_line, const Unit_pair before) {
            const int line = lines.first + int(next_line);
            const Unit_side rim = outer(rimmed(line, 1.0F), outer(rimmed(line + 1, -1.0F), rimmed(line + 2, -1.0F)));
            const int column = nearest_column(line);
            const float2 tip = center(line, column) + float2(0.0F, radius);
            const float2 spoke = place - tip;
            const float distance = metal::length(spoke) / ring;
            const float turn = metal::fract(metal::precise::atan2(spoke.y, spoke.x) / math_tau);
            const auto course = [&](const uint next, const Unit_pair held) {
                const int level = int(distance) + int(next) * (metal::fract(distance) < 0.5F ? -1 : 1);
                const int count = int(metal::rint(math_tau * (float(level) + 0.5F)));
                const int4 name(address(center(line, column)), level, 4);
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
                    return met(state, int4(name.xy, level, 5 + (index + count) % count), 0U, corner, 4U, tip + middle * (ring * (float(level) + 0.5F)), ring, float2(-middle.y, middle.x), rim);
                };
                return level >= 0 ? fold(Steps<2U>(), held, sett) : held;
            };
            return rim.line.value < margin ? fold(Steps<2U>(), before, course) : before;
        });
    }

    auto nearest() const -> Unit_pair { return units.tessellation == material_tessellation_ashlar ? ashlar() : units.tessellation == material_tessellation_fan ? fan() : repeated(); }
};

// --- [LAYING]

inline auto material_units::module(const float2 period) const -> Unit_module {
    constexpr uint longest = 64U;
    const float2 asked = size + joint;
    const bool celled = tessellation == material_tessellation_cell;
    const bool woven = metal::any(float4(cell.along).zw != 0.0F) && metal::any(period > 0.0F);
    const float ratio = !celled ? 0.0F : cell.ratio > 0.0F ? cell.ratio : woven ? metal::rint(asked.x / asked.y) : 0.0F;
    const float height = ratio > 0.0F ? metal::max(asked.y, asked.x / ratio) : asked.y;
    const float2 pitch(ratio > 0.0F ? ratio * height : asked.x, height);
    const Unit_module loose{pitch, pitch - asked, float2(1.0F), float2(0.0F)};
    const float2 along = loose.place(float4(cell.along));
    const float2 up = loose.place(float4(cell.up));
    const auto closed = [&](const float first, const float second) {
        const float shift = safe_div(second, first);
        const uint rows = fold(Steps<longest>(), 1U, [](const uint, const uint held) { return held + 1U; }, [&](const uint held) { return metal::abs(float(held) * shift - metal::rint(float(held) * shift)) * float(longest) >= 1.0F; });
        return float(rows) * float2(1.0F, shift);
    };
    const float2 level = closed(along.y, up.y);
    const float2 upright = closed(along.x, up.x);
    const float2 repeat = celled ? metal::abs(float2(along.y == 0.0F ? along.x : level.x * up.x - level.y * along.x, upright.x * up.y - upright.y * along.y)) : pitch * (tessellation == material_tessellation_ashlar ? 2.0F : 1.0F);
    const float2 count = metal::max(metal::rint(period / repeat), 1.0F);
    const bool2 tiled = period > 0.0F && angle == 0.0F;
    return {pitch, loose.spare, metal::select(float2(1.0F), period / (count * repeat), tiled), metal::select(float2(0.0F), period, tiled)};
}

inline auto material_units::laid(const Surface_state held) const -> Laid_unit {
    const Unit_module grid = module(held.period);
    const Surface_location place{held.site.point - float3(origin, 0.0F), held.site.dx, held.site.dy};
    const Surface_location at = swayed(tolerance, grid.period, seed, turned_by(metal::transpose(rotation(angle)), place));
    const float margin = metal::max(joint.x, joint.y) + metal::max(grid.spare.x, grid.spare.y) + farthest_deviation * (metal::length(tolerance.shift) + metal::length(tolerance.size) + tolerance.wander) + metal::min(metal::max(at.span().x, at.span().y), metal::max(grid.pitch.x, grid.pitch.y));
    const Unit_pair pair = Unit_layout{*this, grid, at, margin}.nearest();
    const Unit unit = pair.first;
    const Unit neighbor = pair.second;

    const bool joined = neighbor.edge.value < FLT_MAX;
    const float half_pixel = 0.5F * metal::length(unit.edge.slope);
    const float seen = noise_visibility(half_pixel / metal::min(unit.half_extent.x, unit.half_extent.y));
    const auto merged = [&] {
        const Dual<2> mean(-2.0F * half_pixel * metal::sin(metal::asin(1.0F - 2.0F * unit.open) / 3.0F), unit.edge.slope);
        return mix(mean, unit.edge + min(neighbor.edge - half_pixel, 0.0F), seen);
    };
    const Dual<2> outline = joined ? merged() : unit.edge;
    const float beside = metal::max(unit.edge.value, 0.0F);
    const float gap = joined ? beside + metal::max(neighbor.edge.value, 0.0F) : 0.0F;
    const Dual<2> bed = held.height + (joined ? mix(unit.face, neighbor.face, metal::min(safe_div(beside, gap), 0.5F)) : unit.face);

    const bool breaking = edge.breaks.share * edge.breaks.size > 0.0F && outline.value > -edge.breaks.size - 2.0F * half_pixel;
    const Dual<2> loss = breaking ? edge.breaks.lost(outline, unit.toward, unit.stock, unit.key) : Dual<2>();
    const float worn = loss.value > 0.0F ? coverage(-loss).value : 0.0F;
    return {held.with<&Surface_state::stock, &Surface_state::period, &Surface_state::edge, &Surface_state::bed, &Surface_state::gap, &Surface_state::element, &Surface_state::part, &Surface_state::wear>(unit.stock, float2(0.0F), outline, bed, gap, unit.key, unit.part, worn)
                .raised(unit.face + edge.fall(outline, depth) - loss),
        unit.local,
        unit.half_extent};
}

inline auto material_units::operator()(const Surface_state held) const -> Surface_state { return laid(held).state; }

#endif
