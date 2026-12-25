#pragma once

#include "../layouts/joints.h"
#include "../layouts/units.h"
#include "../structure/strands.h"
#include "../../shading/primitives.h"
#include "../aggregates/matrix.h"
#include "../stage.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.25F) material_forming {
    material_strands marks MEANING("Scratches of the wire, die or comb that shaped the face");
    material_strands creases MEANING("Folds and tears where clay closed over itself");
    material_spots sand MEANING("Sand of the mold bonded to the face");
    material_spots pores MEANING("Pits left where grains fell or burned out");
    float tear PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Distance marks and creases stray from their line as the clay tears") USUAL(0.0F, 0.004F);
    float swell PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Standard deviation of the face from flat") USUAL(0.0F, 0.002F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Distance between swells") USUAL(0.02F, 0.1F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Departure of marks, cracks and sandy patches each halving keeps") USUAL(0.4F, 0.7F);
    float cracked PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of units that cracked as they dried") USUAL(0.0F, 0.05F);
    float gape PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of a drying crack") USUAL(0.0002F, 0.001F);
    uint32_t seed MEANING("Draw of the mold");
    STAGE
} material_forming;

typedef struct ROLE(finish, 0.5F) material_firing {
    packed_float3 soft TINT("Tint one step of heat too low");
    packed_float3 hard TINT("Tint one step of heat too high");
    packed_float3 heart TINT("Tint of the body beneath the skin, starved of air");
    float sintered PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the skin one step of heat too high") USUAL(0.15F, 0.85F);
    float flashed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of units the flame reached") USUAL(0.0F, 0.4F);
    float heat PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Place of the batch in the kiln, too cool below 0");
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of heat between units") USUAL(0.05F, 0.4F);
    float drift PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of heat across one unit") USUAL(0.05F, 0.4F);
    float strays PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of units burned hotter than the rest, each by its own part of a step") USUAL(0.0F, 0.15F);
    float flash PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Heat the flame added where it licked a face") USUAL(0.0F, 1.0F);
    float front PARAMETER(parameter_unit_meter, 0.0001F, 0.5F, "Distance over which a licked patch fades") USUAL(0.005F, 0.05F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Distance between licked patches") USUAL(0.05F, 0.2F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Departure of heat and of a licked border each halving keeps") USUAL(0.4F, 0.7F);
    float rim PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Heat added at an arris") USUAL(-0.3F, 0.3F);
    float margin PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Distance the heat of an arris reaches in") USUAL(0.002F, 0.02F);
    uint32_t seed MEANING("Draw of the kiln");
    STAGE
} material_firing;

typedef struct ROLE(substance, 1.0F) material_brick {
    material_matrix clay;
    material_forming forming;
    material_firing firing;
    material_units units;
    material_pointing pointing;
    STAGE
} material_brick;

// --- [PRESETS] -------------------------------------------------------------------------

#define TINTED(red, green, blue, pale, deep, hidden) .color = {(pale) * (red), 1.1F * (pale) * (green), 1.2F * (pale) * (blue)}, .dark = {(deep) * (red), (deep) * (green), 1.1F * (deep) * (blue)}, .opacity = hidden
#define PITS(breadth, area, fall, count) {.size = breadth, .share = area, .relief = -(fall), .raggedness = 0.25F, .halvings = count, .seed = 5U}
#define CLAY(red, green, blue, inclusions, ...) {.color = {red, green, blue}, .porosity = 0.22F, .sand = {TINTED(red, green, blue, 1.5F, 0.4F, 0.5F), .size = 0.0008F, .share = 0.2F, .relief = 0.2F, .raggedness = 0.15F, .roughness = 0.82F, .halvings = 1U, .seed = 3U}, .grit = inclusions, .pitch = 0.012F, .persistence = 0.55F, .patch = 0.04F, .marbling = 0.75F, .seed = 1U, __VA_ARGS__}
#define MORTAR(red, green, blue, breadth, ...) {.color = {red, green, blue}, .porosity = 0.28F, .sand = {TINTED(red, green, blue, 1.4F, 0.4F, 0.7F), .size = breadth, .share = 0.5F, .relief = 0.3F, .raggedness = 0.2F, .roughness = 0.87F, .halvings = 2U, .seed = 13U}, .pitch = 0.016F, .persistence = 0.6F, .mottle = 0.12F, .patch = 0.05F, .marbling = 0.75F, .roughness = 0.86F, .seed = 4U, __VA_ARGS__}
#define JOINT(sunk, dished, thinning) {.recess = sunk, .hollow = dished, .fullness = 2.0F, .shed = 1.5708F, .feather = thinning}
#define POINTING(bed, section, ...) {.mortar = bed, .joint = section, .raggedness = 0.6F, .seed = 9U, __VA_ARGS__}
#define WALL(bond, length, height, beside, above, ...) {.size = {length, height}, .joint = {beside, above}, .depth = 0.02F, .cell = material_cell_##bond, .cut = {1.0F, 1.0F, 1.0F}, .turns = 2U, .seed = 5U, __VA_ARGS__}

// --- [LAYING]

PRESET material_tolerance material_tolerance_machined = {.shift = {0.0012F, 0.0006F}, .size = {0.0012F, 0.0006F}, .tilt = {0.006F, 0.016F}, .turn = 0.002F, .thickness = 0.0008F, .wander = 0.0003F, .reach = 0.03F, .raggedness = 0.5F, .drift = 0.001F, .span = 1.5F};
PRESET material_tolerance material_tolerance_molded = {.shift = {0.002F, 0.0012F}, .size = {0.003F, 0.0013F}, .tilt = {0.018F, 0.028F}, .turn = 0.006F, .thickness = 0.0013F, .wander = 0.0009F, .reach = 0.045F, .raggedness = 0.58F, .drift = 0.002F, .span = 1.0F};
PRESET material_tolerance material_tolerance_salvaged = {.shift = {0.004F, 0.0025F}, .size = {0.008F, 0.004F}, .tilt = {0.035F, 0.045F}, .turn = 0.03F, .thickness = 0.004F, .wander = 0.0018F, .reach = 0.055F, .raggedness = 0.55F, .drift = 0.005F, .span = 0.8F};

PRESET material_edge_section material_edge_crisp = {.breaks = {.share = 0.05F, .size = 0.007F, .slope = 0.4F, .jag = 0.25F, .raggedness = 0.6F, .halvings = 2U}, .width = 0.0018F, .depth = 0.0013F, .fullness = 2.0F, .corner = 0.0012F};
PRESET material_edge_section material_edge_bevelled = {.breaks = {.share = 0.03F, .size = 0.007F, .slope = 0.35F, .jag = 0.25F, .raggedness = 0.6F, .halvings = 2U}, .width = 0.005F, .depth = 0.002F, .fullness = 1.7F, .corner = 0.002F};
PRESET material_edge_section material_edge_handled = {.breaks = {.share = 0.1F, .size = 0.02F, .slope = 0.4F, .jag = 0.25F, .raggedness = 0.6F, .halvings = 3U}, .width = 0.0032F, .depth = 0.0023F, .fullness = 2.0F, .corner = 0.0038F};
PRESET material_edge_section material_edge_worn = {.breaks = {.share = 0.4F, .size = 0.034F, .slope = 0.32F, .jag = 0.22F, .raggedness = 0.6F, .halvings = 3U}, .width = 0.011F, .depth = 0.0075F, .fullness = 2.0F, .corner = 0.01F};

// --- [CLAY]

PRESET material_spots material_spots_grog = {.color = {0.42F, 0.3F, 0.2F}, .dark = {0.035F, 0.02F, 0.016F}, .opacity = 0.85F, .size = 0.0026F, .share = 0.008F, .relief = 0.12F, .raggedness = 0.25F, .roughness = 0.8F, .halvings = 2U, .seed = 14U};
PRESET material_spots material_spots_ironstone = {.color = {0.62F, 0.5F, 0.38F}, .dark = {0.07F, 0.018F, 0.008F}, .opacity = 0.95F, .size = 0.0034F, .share = 0.035F, .relief = -0.2F, .raggedness = 0.3F, .roughness = 0.45F, .halvings = 2U, .seed = 14U};
PRESET material_spots material_spots_slag = {.color = {0.16F, 0.1F, 0.07F}, .dark = {0.012F, 0.01F, 0.012F}, .opacity = 0.9F, .size = 0.004F, .share = 0.025F, .relief = 0.2F, .raggedness = 0.25F, .roughness = 0.15F, .halvings = 2U, .seed = 14U};
PRESET material_spots material_spots_pebbles = {.color = {0.42F, 0.33F, 0.24F}, .dark = {0.02F, 0.02F, 0.022F}, .opacity = 1.0F, .size = 0.0042F, .share = 0.3F, .relief = 0.12F, .raggedness = 0.2F, .roughness = 0.75F, .halvings = 2U, .seed = 14U};

PRESET material_matrix material_clay_buff = CLAY(0.42F, 0.262F, 0.165F, material_spots_grog, .relief = 0.0006F, .skin = 0.72F, .mottle = 0.08F, .roughness = 0.7F);
PRESET material_matrix material_clay_ironstone = CLAY(0.43F, 0.262F, 0.138F, material_spots_ironstone, .relief = 0.0008F, .skin = 0.4F, .mottle = 0.08F, .roughness = 0.78F);
PRESET material_matrix material_clay_red = CLAY(0.142F, 0.06F, 0.036F, material_spots_grog, .relief = 0.0006F, .skin = 0.5F, .mottle = 0.16F, .roughness = 0.8F);
PRESET material_matrix material_clay_shale = CLAY(0.29F, 0.128F, 0.079F, material_spots_grog, .relief = 0.0006F, .skin = 0.72F, .mottle = 0.06F, .roughness = 0.68F);
PRESET material_matrix material_clay_terracotta = CLAY(0.285F, 0.11F, 0.067F, material_spots_grog, .relief = 0.0005F, .skin = 0.7F, .mottle = 0.12F, .roughness = 0.74F);

// --- [FORMING]

PRESET material_forming material_forming_extruded = {
    .marks = {.length = 0.12F, .length_spread = 1.0F, .width = 0.0011F, .width_spread = 1.2F, .depth = -0.00013F, .depth_spread = 1.0F, .orientation_spread = 0.015F, .density = 0.35F, .taper = 0.9F, .displaced = 0.2F, .seed = 11U},
    .pores = PITS(0.0026F, 0.009F, 0.45F, 2U), .swell = 0.0002F, .reach = 0.09F, .raggedness = 0.5F, .seed = 2U};
PRESET material_forming material_forming_dragged = {
    .marks = {.length = 0.007F, .length_spread = 1.4F, .width = 0.0013F, .width_spread = 1.2F, .depth = -0.0003F, .depth_spread = 1.2F, .orientation_spread = 0.3F, .density = 0.6F, .taper = 0.7F, .displaced = 0.35F, .seed = 11U},
    .pores = PITS(0.002F, 0.01F, 0.5F, 1U), .tear = 0.0004F, .swell = 0.0002F, .reach = 0.08F, .raggedness = 0.5F, .seed = 2U};
PRESET material_forming material_forming_wirecut = {
    .marks = {.length = 0.012F, .length_spread = 1.6F, .width = 0.0014F, .width_spread = 1.3F, .depth = -0.0007F, .depth_spread = 1.3F, .orientation = 1.5F, .orientation_spread = 0.12F, .density = 0.4F, .taper = 0.8F, .displaced = 0.3F, .seed = 11U},
    .pores = PITS(0.0045F, 0.035F, 0.45F, 2U), .tear = 0.0008F, .swell = 0.0003F, .reach = 0.06F, .raggedness = 0.5F, .seed = 2U};
PRESET material_forming material_forming_waterstruck = {
    .marks = {.length = 0.03F, .length_spread = 1.2F, .width = 0.0012F, .width_spread = 1.0F, .depth = -0.00006F, .depth_spread = 1.0F, .curvature_spread = 15.0F, .orientation = 1.57F, .orientation_spread = 0.4F, .density = 0.12F, .taper = 0.9F, .displaced = 0.1F, .seed = 11U},
    .creases = {.length = 0.03F, .length_spread = 1.0F, .width = 0.0015F, .width_spread = 1.0F, .depth = -0.0004F, .depth_spread = 1.0F, .curvature_spread = 30.0F, .orientation_spread = 1.2F, .density = 0.012F, .taper = 0.9F, .displaced = 0.2F, .seed = 12U},
    .pores = PITS(0.003F, 0.008F, 0.4F, 2U), .tear = 0.001F, .swell = 0.0012F, .reach = 0.07F, .raggedness = 0.5F, .cracked = 0.02F, .gape = 0.0006F, .seed = 2U};
PRESET material_forming material_forming_sandfaced = {
    .marks = {.length = 0.012F, .length_spread = 1.6F, .width = 0.0006F, .width_spread = 1.4F, .depth = -0.00012F, .depth_spread = 1.4F, .curvature_spread = 30.0F, .orientation = 1.5708F, .orientation_spread = 0.5F, .density = 0.18F, .taper = 0.9F, .displaced = 0.4F, .seed = 11U},
    .creases = {.length = 0.02F, .length_spread = 1.4F, .width = 0.002F, .width_spread = 1.2F, .depth = -0.0005F, .depth_spread = 1.2F, .curvature_spread = 30.0F, .orientation_spread = 0.8F, .density = 0.008F, .taper = 0.9F, .displaced = 0.2F, .seed = 12U},
    .sand = {TINTED(0.16F, 0.062F, 0.036F, 1.8F, 0.45F, 0.5F), .size = 0.0016F, .share = 0.9F, .relief = 0.7F, .raggedness = 0.2F, .roughness = 0.82F, .halvings = 1U, .seed = 6U},
    .pores = PITS(0.005F, 0.015F, 0.45F, 2U), .tear = 0.0015F, .swell = 0.0004F, .reach = 0.05F, .raggedness = 0.5F, .cracked = 0.02F, .gape = 0.0006F, .seed = 2U};
PRESET material_forming material_forming_handmade = {
    .marks = {.length = 0.02F, .length_spread = 1.5F, .width = 0.0005F, .width_spread = 1.0F, .depth = -0.00012F, .depth_spread = 1.0F, .curvature_spread = 20.0F, .orientation_spread = 1.0F, .density = 0.12F, .taper = 0.8F, .displaced = 0.3F, .seed = 11U},
    .creases = {.length = 0.035F, .length_spread = 1.0F, .width = 0.0028F, .width_spread = 1.0F, .depth = -0.0011F, .depth_spread = 1.2F, .curvature_spread = 30.0F, .orientation_spread = 0.5F, .density = 0.03F, .taper = 0.9F, .displaced = 0.3F, .seed = 12U},
    .sand = {TINTED(0.15F, 0.07F, 0.045F, 1.5F, 0.5F, 0.35F), .size = 0.0008F, .share = 0.3F, .relief = 0.3F, .raggedness = 0.2F, .roughness = 0.88F, .halvings = 1U, .seed = 6U},
    .pores = PITS(0.004F, 0.025F, 0.5F, 2U), .tear = 0.0012F, .swell = 0.0009F, .reach = 0.05F, .raggedness = 0.5F, .cracked = 0.03F, .gape = 0.0008F, .seed = 2U};
PRESET material_forming material_forming_pressed = {
    .marks = {.length = 0.05F, .length_spread = 1.5F, .width = 0.0004F, .width_spread = 1.0F, .depth = -0.00003F, .depth_spread = 1.0F, .orientation_spread = 1.4F, .density = 0.04F, .taper = 0.9F, .seed = 11U},
    .pores = PITS(0.0018F, 0.006F, 0.35F, 1U), .swell = 0.00025F, .reach = 0.07F, .raggedness = 0.5F, .seed = 2U};

// --- [FIRING]

PRESET material_firing material_firing_even = {.soft = {1.12F, 1.1F, 1.06F}, .flashed = 0.02F, .hard = {0.82F, 0.84F, 0.9F}, .sintered = 0.55F, .heart = {0.92F, 0.9F, 0.9F}, .spread = 0.12F, .drift = 0.18F, .strays = 0.01F, .flash = 0.3F, .front = 0.03F, .reach = 0.1F, .raggedness = 0.5F, .rim = -0.15F, .margin = 0.004F, .seed = 3U};
PRESET material_firing material_firing_clamp = {.soft = {1.45F, 1.4F, 1.28F}, .flashed = 0.18F, .hard = {0.48F, 0.62F, 0.72F}, .sintered = 0.74F, .heart = {1.15F, 1.05F, 1.0F}, .spread = 0.16F, .drift = 0.3F, .strays = 0.06F, .flash = 0.7F, .front = 0.035F, .reach = 0.085F, .raggedness = 0.5F, .rim = 0.3F, .margin = 0.003F, .seed = 3U};
PRESET material_firing material_firing_flashed = {.soft = {1.25F, 1.33F, 1.45F}, .flashed = 0.35F, .hard = {0.4F, 0.32F, 0.45F}, .sintered = 0.4F, .heart = {1.1F, 1.0F, 0.95F}, .spread = 0.22F, .drift = 0.2F, .strays = 0.03F, .flash = 0.9F, .front = 0.1F, .reach = 0.12F, .raggedness = 0.4F, .rim = 0.25F, .margin = 0.01F, .seed = 3U};
PRESET material_firing material_firing_vitrified = {.soft = {1.45F, 1.12F, 0.95F}, .flashed = 0.3F, .hard = {0.62F, 0.72F, 0.8F}, .sintered = 0.36F, .heart = {1.9F, 1.2F, 0.95F}, .heat = 0.15F, .spread = 0.2F, .drift = 0.3F, .strays = 0.06F, .flash = -0.6F, .front = 0.03F, .reach = 0.07F, .raggedness = 0.5F, .rim = -0.7F, .margin = 0.004F, .seed = 3U};

// --- [POINTING]

PRESET material_pointing material_pointing_cement = POINTING(MORTAR(0.27F, 0.243F, 0.202F, 0.0014F, .relief = 0.00025F), JOINT(0.0055F, 0.002F, 3.0F), .smear = 0.03F, .reach = 0.005F);
PRESET material_pointing material_pointing_lime = POINTING(MORTAR(0.225F, 0.188F, 0.132F, 0.0022F, .relief = 0.0006F), JOINT(0.0032F, 0.0008F, 0.8F), .missing = 0.02F, .cavity = 0.01F, .crumble = 0.04F, .smear = 0.07F, .reach = 0.014F);
PRESET material_pointing material_pointing_sanded = POINTING(MORTAR(0.27F, 0.225F, 0.17F, 0.0017F, .relief = 0.00045F), JOINT(0.0045F, 0.0016F, 2.0F), .missing = 0.012F, .cavity = 0.007F, .crumble = 0.035F, .smear = 0.04F, .reach = 0.012F);

// --- [WALLS]

PRESET material_brick material_brick_extruded = {.clay = material_clay_buff, .forming = material_forming_extruded, .firing = material_firing_even,
    .units = WALL(third, 0.24F, 0.0669F, 0.01F, 0.01F, .tolerance = material_tolerance_machined, .edge = material_edge_bevelled), .pointing = material_pointing_cement};
PRESET material_brick material_brick_dragged = {.clay = CLAY(0.112F, 0.028F, 0.0142F, material_spots_grog, .relief = 0.0006F, .skin = 0.88F, .mottle = 0.06F, .roughness = 0.7F), .forming = material_forming_dragged, .firing = material_firing_even,
    .units = WALL(running, 0.2365F, 0.07F, 0.0105F, 0.0095F, .tolerance = material_tolerance_machined, .edge = material_edge_crisp), .pointing = material_pointing_cement};
PRESET material_brick material_brick_wirecut = {.clay = material_clay_ironstone, .forming = material_forming_wirecut,
    .firing = {.soft = {1.1F, 1.22F, 1.45F}, .flashed = 0.15F, .hard = {0.92F, 0.76F, 0.55F}, .sintered = 0.6F, .heart = {1.0F, 0.95F, 0.9F}, .spread = 0.2F, .drift = 0.4F, .strays = 0.02F, .flash = 0.5F, .front = 0.06F, .reach = 0.07F, .raggedness = 0.5F, .rim = 0.1F, .margin = 0.004F, .seed = 3U},
    .units = WALL(running, 0.2695F, 0.0887F, 0.0105F, 0.0105F, .tolerance = material_tolerance_machined, .edge = material_edge_crisp), .pointing = POINTING(MORTAR(0.27F, 0.255F, 0.235F, 0.0012F, .relief = 0.0003F), JOINT(0.0065F, 0.002F, 3.0F), .smear = 0.03F, .reach = 0.005F)};
PRESET material_brick material_brick_pressed = {.clay = material_clay_shale, .forming = material_forming_pressed, .firing = material_firing_even,
    .units = WALL(running, 0.1995F, 0.0607F, 0.0085F, 0.009F, .tolerance = {.shift = {0.0008F, 0.0004F}, .size = {0.0006F, 0.0003F}, .tilt = {0.004F, 0.01F}, .turn = 0.001F, .thickness = 0.0005F, .wander = 0.00015F, .reach = 0.03F, .raggedness = 0.5F, .drift = 0.0008F, .span = 2.0F}, .edge = material_edge_eased), .pointing = material_pointing_cement};
PRESET material_brick material_brick_waterstruck = {.clay = material_clay_terracotta, .forming = material_forming_waterstruck, .firing = material_firing_flashed,
    .units = {.size = {0.0907F, 0.127F}, .joint = {0.0028F, 0.003F}, .depth = 0.006F, .cell = {.corners = {{.reach = {0.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 1.0F}}}, .parts = {{.sides = 2U}}, .along = {1.0F, 0.0F, 0.0F, 0.0F}, .up = {0.375F, 0.0F, 0.0F, 1.0F}}, .scatter = {0.1F, 0.0F}, .tolerance = material_tolerance_molded, .edge = material_edge_handled, .cut = {1.0F, 1.0F, 1.0F}, .turns = 2U, .seed = 5U},
    .pointing = POINTING(MORTAR(0.24F, 0.125F, 0.075F, 0.001F, .relief = 0.0003F), JOINT(0.003F, 0.0F, 1.5F), .smear = 0.05F, .reach = 0.01F)};
PRESET material_brick material_brick_sandfaced = {.clay = CLAY(0.142F, 0.054F, 0.031F, material_spots_grog, .relief = 0.0004F, .skin = 0.5F, .mottle = 0.13F, .roughness = 0.785F), .forming = material_forming_sandfaced, .firing = material_firing_clamp,
    .units = WALL(flemish, 0.25F, 0.0685F, 0.0117F, 0.0117F, .scatter = {0.03F, 0.0F}, .tolerance = material_tolerance_molded, .edge = material_edge_handled), .pointing = material_pointing_sanded};
PRESET material_brick material_brick_molded = {.clay = CLAY(0.29F, 0.124F, 0.07F, material_spots_grog, .relief = 0.0005F, .skin = 0.6F, .mottle = 0.1F, .roughness = 0.82F), .forming = material_forming_sandfaced,
    .firing = {.soft = {1.12F, 1.22F, 1.25F}, .flashed = 0.2F, .hard = {0.55F, 0.82F, 1.0F}, .sintered = 0.72F, .heart = {1.0F, 0.95F, 0.95F}, .spread = 0.18F, .drift = 0.24F, .strays = 0.06F, .flash = 0.4F, .front = 0.05F, .reach = 0.12F, .raggedness = 0.5F, .rim = -0.2F, .margin = 0.008F, .seed = 3U},
    .units = WALL(running, 0.216F, 0.0577F, 0.015F, 0.016F, .tolerance = material_tolerance_molded, .edge = material_edge_handled), .pointing = POINTING(MORTAR(0.215F, 0.185F, 0.145F, 0.0012F, .relief = 0.0005F), JOINT(0.0045F, 0.0018F, 1.5F), .smear = 0.08F, .reach = 0.012F)};
PRESET material_brick material_brick_handmade = {.clay = material_clay_red, .forming = material_forming_handmade, .firing = material_firing_clamp,
    .units = WALL(flemish, 0.225F, 0.0703F, 0.013F, 0.013F, .tolerance = material_tolerance_molded, .edge = material_edge_handled), .pointing = material_pointing_lime};
PRESET material_brick material_brick_clinker = {.clay = CLAY(0.05F, 0.041F, 0.038F, material_spots_slag, .relief = 0.0005F, .skin = 0.55F, .mottle = 0.16F, .roughness = 0.62F), .forming = material_forming_waterstruck, .firing = material_firing_vitrified,
    .units = WALL(english, 0.221F, 0.0666F, 0.014F, 0.016F, .tolerance = material_tolerance_molded, .edge = material_edge_handled), .pointing = POINTING(MORTAR(0.04F, 0.038F, 0.036F, 0.0016F, .relief = 0.0006F), JOINT(0.008F, 0.0F, 1.5F), .smear = 0.03F, .reach = 0.005F)};
PRESET material_brick material_brick_reclaimed = {.clay = CLAY(0.38F, 0.165F, 0.072F, material_spots_grog, .relief = 0.0008F, .skin = 0.3F, .mottle = 0.15F, .roughness = 0.88F), .forming = material_forming_handmade,
    .firing = {.soft = {1.08F, 1.7F, 2.1F}, .flashed = 0.1F, .hard = {0.85F, 0.62F, 0.5F}, .sintered = 0.8F, .heart = {1.0F, 1.0F, 1.0F}, .spread = 0.5F, .drift = 0.24F, .strays = 0.04F, .flash = 0.4F, .front = 0.04F, .reach = 0.1F, .raggedness = 0.5F, .seed = 3U},
    .units = WALL(running, 0.146F, 0.043F, 0.024F, 0.024F, .scatter = {0.32F, 0.0F}, .tolerance = material_tolerance_salvaged, .edge = material_edge_worn), .pointing = POINTING(MORTAR(0.63F, 0.54F, 0.44F, 0.0014F, .grit = material_spots_pebbles, .relief = 0.0004F), JOINT(0.0005F, 0.0F, 0.5F), .smear = 0.08F, .reach = 0.012F)};
PRESET material_brick material_brick_tumbled = {.clay = CLAY(0.23F, 0.092F, 0.048F, material_spots_grog, .relief = 0.0007F, .skin = 0.2F, .mottle = 0.3F, .roughness = 0.9F), .forming = material_forming_handmade,
    .firing = {.soft = {1.75F, 1.8F, 1.85F}, .flashed = 0.3F, .hard = {0.4F, 0.5F, 0.58F}, .sintered = 0.75F, .heart = {1.15F, 1.0F, 0.9F}, .spread = 0.3F, .drift = 0.42F, .strays = 0.05F, .flash = 0.6F, .front = 0.03F, .reach = 0.07F, .raggedness = 0.55F, .rim = 0.25F, .margin = 0.004F, .seed = 3U},
    .units = WALL(flemish, 0.186F, 0.052F, 0.014F, 0.014F, .scatter = {0.1F, 0.0F}, .tolerance = material_tolerance_salvaged, .edge = material_edge_worn), .pointing = POINTING(MORTAR(0.33F, 0.265F, 0.195F, 0.0022F, .relief = 0.0008F), JOINT(0.012F, 0.003F, 0.8F), .missing = 0.06F, .cavity = 0.02F, .crumble = 0.045F, .smear = 0.12F, .reach = 0.02F)};

#undef TINTED
#undef PITS
#undef CLAY
#undef MORTAR
#undef JOINT
#undef POINTING
#undef WALL

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FORMING]

inline auto material_forming::operator()(const Surface_state held) const -> Surface_state {
    const float formed = 1.0F - held.wear;
    const Strand_guide face = straight_guide(held.stock, 0.0F);
    const auto drawn = [&](const material_strands strands, const uint stream) {
        const Dual<2> stray = ruggedness(held.stock, 2.0F * farthest_deviation * strands.length, raggedness, branch(stream, 1U)) * tear;
        const Strand_sample mark = strands(face.steered(stray));
        return Strand_sample{mark.height * exp(undulation(held.stock, strands.length, branch(stream, 2U))), mark.spread, mark.clear, mark.tangent, mark.place, mark.order, mark.element};
    };
    const float4 dried = unit_draws(int4(int(held.element), 1, 0, 0), seed);
    const auto split = [&] {
        constexpr float bent = 0.25F;
        const float apart = 2.0F * farthest_deviation * reach;
        const Dual<2> across = plane_axis(held.stock, bearing(math_tau * dried.y));
        const Dual<2> distance = across - apart * metal::rint(across.value / apart) + ruggedness(held.stock, farthest_deviation * reach, raggedness, branch(seed, 4U)) * (bent * reach);
        return swept([width = gape](const float at) { return metal::min(farthest_deviation * (metal::abs(at) - 0.5F * width), 0.0F); }, distance);
    };
    const bool broke = dried.x < cracked;
    const Strand_sample tooled = (marks.density > 0.0F ? drawn(marks, marks.seed) : empty_strands()) + (creases.density > 0.0F ? drawn(creases, creases.seed) : empty_strands());
    const Dual<2> skin = undulation(held.stock, reach, branch(seed, 1U)) * swell + tooled.height * formed + (broke ? split() : Dual<2>());
    const Surface_state shaped = held.with<&Surface_state::surface>(roughened(held.surface, tooled.spread * formed, held.stock)).raised(skin);
    const float patch = formed * exceeding(ruggedness(held.stock, reach, raggedness, branch(seed, 5U)), 0.0F, 2.0F).value;
    return sand.settled(pores.settled(shaped, patch), patch);
}

// --- [FIRING]

inline auto material_firing::operator()(const Surface_state held) const -> Surface_state {
    const float4 draw = unit_draws(int4(int(held.element), 0, 0, 0), seed);
    const float2 kiln = normal_quantile(draw.xy);
    const float between = spread * kiln.x + metal::max(1.0F - safe_div(draw.z, strays, INFINITY), 0.0F);
    const float across = drift * ruggedness(held.stock, reach, raggedness, branch(seed, 1U)).value;
    const auto licked = [&] { return flash * exceeding(ruggedness(held.stock, reach, raggedness, branch(seed, 2U)), 0.5F * front / reach - kiln.y, front / reach).value; };
    const auto scorched = [&] { return rim * metal::exp(metal::min(held.edge.value, 0.0F) / margin + undulation(held.stock, farthest_deviation * margin, branch(seed, 3U)).value); };
    const float skinned = (draw.w < flashed ? licked() : 0.0F) + (rim != 0.0F && held.edge.value > -2.0F * farthest_deviation * margin ? scorched() : 0.0F);
    const float hotter = metal::clamp(heat + between + across + skinned * (1.0F - held.wear), -1.0F, 1.0F);
    const float3 cool = metal::log(metal::max(float3(soft), FLT_MIN));
    const float3 hot = metal::log(metal::max(float3(hard), FLT_MIN));
    const float3 tint = metal::exp(0.5F * hotter * (hot - cool + hotter * (hot + cool)));
    const float closed = metal::max(hotter, 0.0F) * (1.0F - held.wear);
    auto surface = held.surface;
    surface.base.rgb = tinted(surface.base.rgb, tint * metal::mix(float3(1.0F), float3(heart), held.wear));
    surface.roughness = metal::mix(surface.roughness, sintered, closed);
    return held.with<&Surface_state::surface, &Surface_state::pores>(surface, held.pores * (1.0F - closed));
}

// --- [WALL]

inline auto material_brick::operator()(const Surface_state held) const -> Surface_state { return held >> units >> clay >> forming >> firing >> pointing; }

#endif
