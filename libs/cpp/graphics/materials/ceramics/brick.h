#pragma once

#include "../layouts/units.h"
#include "../structure/strands.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_iron_spots {
    simd_float4 pale MEANING("Color of the palest speck, linear Rec.709, and the share of the ground it hides");
    simd_float4 dark MEANING("Color of the darkest speck, linear Rec.709, and the roughness of all");
    float size PARAMETER(parameter_unit_meter, 0.00001F, 0.05F, "Diameter of the largest speck") USUAL(0.0003F, 0.006F);
    float share PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Area the specks take") USUAL(0.0F, 0.6F);
    float proud PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Rise of a speck over its radius, a pit where it fell out below 0") USUAL(-0.6F, 0.6F);
    uint32_t sieves PARAMETER(parameter_unit_one, 0, 6, "Sizes present, each half the last");
} material_iron_spots;

typedef struct material_matrix {
    simd_float4 color MEANING("Color of the matrix, linear Rec.709, and its porosity");
    material_iron_spots sand;
    material_iron_spots grit;
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Standard deviation of a broken face") USUAL(0.0F, 0.0006F);
    float pitch PARAMETER(parameter_unit_meter, 0.0001F, 0.5F, "Longest distance between rises") USUAL(0.002F, 0.03F);
    float persistence PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height each halving of that distance keeps") USUAL(0.45F, 0.75F);
    float skin PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that relief a formed face keeps");
    float mottle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of tone from uneven mixing") USUAL(0.02F, 0.2F);
    float patch PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between patches of tone") USUAL(0.01F, 0.1F);
    float marbling PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Tone each halving of that distance keeps") USUAL(0.5F, 0.85F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the dry matrix") USUAL(0.7F, 0.95F);
    uint32_t seed MEANING("Draw of the batch");
    STAGE
} material_matrix;

typedef struct material_forming {
    material_strands marks MEANING("Scratches of the wire, die or comb that shaped the face");
    material_strands creases MEANING("Folds and tears where clay closed over itself");
    material_iron_spots sand MEANING("Sand of the mold bonded to the face");
    material_iron_spots pores MEANING("Pits left where grains fell or burned out");
    float tear PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Distance marks and creases stray from their line as the clay tears") USUAL(0.0F, 0.004F);
    float swell PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Standard deviation of the face from flat") USUAL(0.0F, 0.002F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Distance between swells") USUAL(0.02F, 0.1F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Departure of marks, cracks and sandy patches each halving keeps") USUAL(0.4F, 0.7F);
    float cracked PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of units that cracked as they dried") USUAL(0.0F, 0.05F);
    float gape PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of a drying crack") USUAL(0.0002F, 0.001F);
    uint32_t seed MEANING("Draw of the mold");
    STAGE
} material_forming;

typedef struct material_firing {
    simd_float4 soft MEANING("Tint one step of heat too low, and the share of units the flame reached");
    simd_float4 hard MEANING("Tint one step of heat too high, and the roughness the skin sinters to");
    simd_float4 heart MEANING("Tint of the body beneath the skin, starved of air, and its weight");
    float heat PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Place of the batch in the kiln, too cool below 0");
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of heat between units") USUAL(0.05F, 0.4F);
    float drift PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of heat across one unit") USUAL(0.05F, 0.4F);
    float strays PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of units burned a step hotter than the rest") USUAL(0.0F, 0.15F);
    float flash PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Heat the flame added where it licked a face") USUAL(0.0F, 1.0F);
    float front PARAMETER(parameter_unit_meter, 0.0001F, 0.5F, "Distance over which a licked patch fades") USUAL(0.005F, 0.05F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Distance between licked patches") USUAL(0.05F, 0.2F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Departure of heat and of a licked border each halving keeps") USUAL(0.4F, 0.7F);
    float rim PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Heat added at an arris") USUAL(-0.3F, 0.3F);
    float margin PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Distance the heat of an arris reaches in") USUAL(0.002F, 0.02F);
    uint32_t seed MEANING("Draw of the kiln");
    STAGE
} material_firing;

typedef struct material_pointing {
    material_matrix mortar;
    float smear PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the arris mortar stained") USUAL(0.0F, 0.5F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 0.2F, "Distance the stain spreads from the joint") USUAL(0.002F, 0.03F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Departure of its border each halving keeps") USUAL(0.4F, 0.7F);
} material_pointing;

typedef struct material_brick {
    material_units units;
    material_matrix clay;
    material_forming forming;
    material_firing firing;
    material_pointing pointing;
    STAGE
} material_brick;

enum { material_brick_clay = 0U, material_brick_mortar = 1U };

// --- [PRESETS] -------------------------------------------------------------------------

// --- [CLAY]

PRESET material_matrix material_clay_red = {.color = {0.135F, 0.062F, 0.04F, 0.25F},
    .sand = {.pale = {0.2F, 0.11F, 0.07F, 0.5F}, .dark = {0.05F, 0.03F, 0.025F, 0.85F}, .size = 0.0009F, .share = 0.25F, .proud = 0.25F, .sieves = 2U},
    .grit = {.pale = {0.35F, 0.28F, 0.2F, 0.8F}, .dark = {0.03F, 0.02F, 0.018F, 0.8F}, .size = 0.003F, .share = 0.01F, .proud = 0.15F, .sieves = 2U},
    .relief = 0.0005F, .pitch = 0.012F, .persistence = 0.55F, .skin = 0.5F, .mottle = 0.14F, .patch = 0.03F, .marbling = 0.75F, .roughness = 0.82F, .seed = 1U};
PRESET material_matrix material_clay_shale = {.color = {0.29F, 0.128F, 0.079F, 0.08F},
    .sand = {.pale = {0.36F, 0.2F, 0.13F, 0.4F}, .dark = {0.15F, 0.07F, 0.05F, 0.75F}, .size = 0.0006F, .share = 0.12F, .proud = 0.1F, .sieves = 2U},
    .grit = {.pale = {0.5F, 0.42F, 0.34F, 0.7F}, .dark = {0.1F, 0.05F, 0.04F, 0.75F}, .size = 0.0012F, .share = 0.002F, .proud = 0.1F, .sieves = 1U},
    .relief = 0.0006F, .pitch = 0.01F, .persistence = 0.55F, .skin = 0.1F, .mottle = 0.035F, .patch = 0.05F, .marbling = 0.75F, .roughness = 0.68F, .seed = 1U};
PRESET material_matrix material_clay_buff = {.color = {0.43F, 0.25F, 0.141F, 0.12F},
    .sand = {.pale = {0.52F, 0.35F, 0.22F, 0.4F}, .dark = {0.32F, 0.17F, 0.09F, 0.75F}, .size = 0.0005F, .share = 0.1F, .proud = 0.1F, .sieves = 2U},
    .grit = {.pale = {0.6F, 0.5F, 0.4F, 0.5F}, .dark = {0.09F, 0.05F, 0.03F, 0.7F}, .size = 0.0014F, .share = 0.0015F, .proud = -0.1F, .sieves = 2U},
    .relief = 0.0006F, .pitch = 0.012F, .persistence = 0.55F, .skin = 0.08F, .mottle = 0.02F, .patch = 0.06F, .marbling = 0.75F, .roughness = 0.7F, .seed = 1U};
PRESET material_matrix material_clay_ironstone = {.color = {0.43F, 0.262F, 0.138F, 0.2F},
    .sand = {.pale = {0.58F, 0.42F, 0.27F, 0.6F}, .dark = {0.28F, 0.14F, 0.06F, 0.8F}, .size = 0.0008F, .share = 0.18F, .proud = 0.2F, .sieves = 2U},
    .grit = {.pale = {0.62F, 0.5F, 0.38F, 0.95F}, .dark = {0.07F, 0.018F, 0.008F, 0.45F}, .size = 0.0034F, .share = 0.035F, .proud = -0.2F, .sieves = 3U},
    .relief = 0.0008F, .pitch = 0.012F, .persistence = 0.62F, .skin = 0.6F, .mottle = 0.08F, .patch = 0.04F, .marbling = 0.75F, .roughness = 0.78F, .seed = 1U};
PRESET material_matrix material_clay_terracotta = {.color = {0.285F, 0.11F, 0.067F, 0.18F},
    .sand = {.pale = {0.42F, 0.24F, 0.15F, 0.55F}, .dark = {0.12F, 0.045F, 0.03F, 0.75F}, .size = 0.0008F, .share = 0.16F, .proud = 0.12F, .sieves = 2U},
    .grit = {.pale = {0.58F, 0.45F, 0.3F, 0.95F}, .dark = {0.05F, 0.025F, 0.02F, 0.75F}, .size = 0.003F, .share = 0.012F, .proud = 0.05F, .sieves = 3U},
    .relief = 0.0005F, .pitch = 0.016F, .persistence = 0.5F, .skin = 0.3F, .mottle = 0.12F, .patch = 0.05F, .marbling = 0.75F, .roughness = 0.74F, .seed = 1U};

// --- [FORMING]

PRESET material_forming material_forming_extruded = {
    .marks = {.length = 0.12F, .length_spread = 1.0F, .width = 0.0009F, .width_spread = 1.2F, .depth = -0.00004F, .depth_spread = 1.0F, .orientation_spread = 0.015F, .density = 0.35F, .taper = 0.9F, .displaced = 0.2F, .seed = 11U},
    .pores = {.dark = {0.0F, 0.0F, 0.0F, 0.8F}, .size = 0.002F, .share = 0.003F, .proud = -0.4F, .sieves = 2U},
    .swell = 0.0002F, .reach = 0.09F, .raggedness = 0.5F, .seed = 2U};
PRESET material_forming material_forming_dragged = {
    .marks = {.length = 0.007F, .length_spread = 1.4F, .width = 0.0013F, .width_spread = 1.2F, .depth = -0.0003F, .depth_spread = 1.2F, .orientation_spread = 0.3F, .density = 0.6F, .taper = 0.7F, .displaced = 0.35F, .seed = 11U},
    .pores = {.dark = {0.0F, 0.0F, 0.0F, 0.85F}, .size = 0.002F, .share = 0.01F, .proud = -0.5F, .sieves = 2U},
    .swell = 0.0002F, .reach = 0.08F, .raggedness = 0.5F, .seed = 2U};
PRESET material_forming material_forming_wirecut = {
    .marks = {.length = 0.012F, .length_spread = 1.6F, .width = 0.0014F, .width_spread = 1.3F, .depth = -0.0004F, .depth_spread = 1.3F, .orientation = 1.5F, .orientation_spread = 0.12F, .density = 0.4F, .taper = 0.8F, .displaced = 0.3F, .seed = 11U},
    .pores = {.dark = {0.0F, 0.0F, 0.0F, 0.85F}, .size = 0.0045F, .share = 0.035F, .proud = -0.45F, .sieves = 3U},
    .swell = 0.0003F, .reach = 0.06F, .raggedness = 0.5F, .seed = 2U};
PRESET material_forming material_forming_waterstruck = {
    .marks = {.length = 0.03F, .length_spread = 1.2F, .width = 0.0012F, .width_spread = 1.0F, .depth = -0.00006F, .depth_spread = 1.0F, .curvature_spread = 15.0F, .orientation = 1.57F, .orientation_spread = 0.4F, .density = 0.12F, .taper = 0.9F, .displaced = 0.1F, .seed = 11U},
    .creases = {.length = 0.03F, .length_spread = 1.0F, .width = 0.0015F, .width_spread = 1.0F, .depth = -0.0004F, .depth_spread = 1.0F, .curvature_spread = 30.0F, .orientation_spread = 1.2F, .density = 0.012F, .taper = 0.9F, .displaced = 0.2F, .seed = 12U},
    .pores = {.dark = {0.0F, 0.0F, 0.0F, 0.8F}, .size = 0.003F, .share = 0.008F, .proud = -0.4F, .sieves = 3U},
    .tear = 0.001F, .swell = 0.0012F, .reach = 0.07F, .raggedness = 0.5F, .seed = 2U};
PRESET material_forming material_forming_molded = {
    .creases = {.length = 0.025F, .length_spread = 1.2F, .width = 0.0026F, .width_spread = 1.0F, .depth = -0.0006F, .depth_spread = 1.2F, .curvature_spread = 40.0F, .orientation = 0.3F, .orientation_spread = 0.7F, .density = 0.05F, .taper = 0.9F, .displaced = 0.2F, .seed = 12U},
    .sand = {.pale = {0.42F, 0.2F, 0.12F, 0.45F}, .dark = {0.16F, 0.06F, 0.035F, 0.9F}, .size = 0.0009F, .share = 0.55F, .proud = 0.35F, .sieves = 2U},
    .pores = {.dark = {0.0F, 0.0F, 0.0F, 0.9F}, .size = 0.004F, .share = 0.02F, .proud = -0.35F, .sieves = 3U},
    .tear = 0.0012F, .swell = 0.0006F, .reach = 0.05F, .raggedness = 0.5F, .cracked = 0.02F, .gape = 0.0006F, .seed = 2U};
PRESET material_forming material_forming_sandfaced = {
    .marks = {.length = 0.012F, .length_spread = 1.6F, .width = 0.0006F, .width_spread = 1.4F, .depth = -0.00018F, .depth_spread = 1.4F, .curvature_spread = 30.0F, .orientation = 1.5708F, .orientation_spread = 0.35F, .density = 0.3F, .taper = 0.9F, .displaced = 0.4F, .seed = 11U},
    .creases = {.length = 0.02F, .length_spread = 1.4F, .width = 0.002F, .width_spread = 1.2F, .depth = -0.0006F, .depth_spread = 1.2F, .curvature_spread = 30.0F, .orientation_spread = 0.8F, .density = 0.012F, .taper = 0.9F, .displaced = 0.2F, .seed = 12U},
    .sand = {.pale = {0.22F, 0.09F, 0.055F, 0.3F}, .dark = {0.08F, 0.03F, 0.018F, 0.82F}, .size = 0.0013F, .share = 0.5F, .proud = 0.45F, .sieves = 2U},
    .pores = {.dark = {0.0F, 0.0F, 0.0F, 0.85F}, .size = 0.005F, .share = 0.02F, .proud = -0.45F, .sieves = 3U},
    .tear = 0.0015F, .swell = 0.0004F, .reach = 0.05F, .raggedness = 0.5F, .cracked = 0.02F, .gape = 0.0006F, .seed = 2U};
PRESET material_forming material_forming_handmade = {
    .marks = {.length = 0.02F, .length_spread = 1.5F, .width = 0.0005F, .width_spread = 1.0F, .depth = -0.00012F, .depth_spread = 1.0F, .curvature_spread = 20.0F, .orientation_spread = 1.0F, .density = 0.12F, .taper = 0.8F, .displaced = 0.3F, .seed = 11U},
    .creases = {.length = 0.035F, .length_spread = 1.0F, .width = 0.0028F, .width_spread = 1.0F, .depth = -0.0011F, .depth_spread = 1.2F, .curvature_spread = 30.0F, .orientation_spread = 0.5F, .density = 0.03F, .taper = 0.9F, .displaced = 0.3F, .seed = 12U},
    .sand = {.pale = {0.24F, 0.13F, 0.085F, 0.35F}, .dark = {0.07F, 0.035F, 0.025F, 0.9F}, .size = 0.0008F, .share = 0.3F, .proud = 0.3F, .sieves = 2U},
    .pores = {.dark = {0.0F, 0.0F, 0.0F, 0.9F}, .size = 0.004F, .share = 0.025F, .proud = -0.5F, .sieves = 3U},
    .tear = 0.0012F, .swell = 0.0009F, .reach = 0.05F, .raggedness = 0.5F, .cracked = 0.03F, .gape = 0.0008F, .seed = 2U};
PRESET material_forming material_forming_pressed = {
    .marks = {.length = 0.05F, .length_spread = 1.5F, .width = 0.0004F, .width_spread = 1.0F, .depth = -0.00003F, .depth_spread = 1.0F, .orientation_spread = 1.4F, .density = 0.04F, .taper = 0.9F, .seed = 11U},
    .pores = {.dark = {0.0F, 0.0F, 0.0F, 0.75F}, .size = 0.0012F, .share = 0.002F, .proud = -0.3F, .sieves = 2U},
    .swell = 0.0001F, .reach = 0.07F, .raggedness = 0.5F, .seed = 2U};

// --- [FIRING]

PRESET material_firing material_firing_even = {.soft = {1.12F, 1.1F, 1.06F, 0.02F}, .hard = {0.82F, 0.84F, 0.9F, 0.55F}, .heart = {0.92F, 0.9F, 0.9F, 1.0F},
    .spread = 0.18F, .drift = 0.12F, .strays = 0.01F, .flash = 0.3F, .front = 0.03F, .reach = 0.1F, .raggedness = 0.5F, .rim = -0.15F, .margin = 0.004F, .seed = 3U};
PRESET material_firing material_firing_clamp = {.soft = {1.5F, 1.45F, 1.3F, 0.22F}, .hard = {0.45F, 0.6F, 0.7F, 0.72F}, .heart = {1.15F, 1.05F, 1.0F, 1.0F},
    .spread = 0.16F, .drift = 0.3F, .strays = 0.06F, .flash = 0.6F, .front = 0.04F, .reach = 0.09F, .raggedness = 0.5F, .rim = 0.3F, .margin = 0.006F, .seed = 3U};
PRESET material_firing material_firing_flashed = {.soft = {1.3F, 1.35F, 1.4F, 0.3F}, .hard = {0.4F, 0.32F, 0.45F, 0.4F}, .heart = {1.1F, 1.0F, 0.95F, 1.0F},
    .spread = 0.22F, .drift = 0.24F, .strays = 0.03F, .flash = 0.9F, .front = 0.1F, .reach = 0.12F, .raggedness = 0.5F, .rim = 0.25F, .margin = 0.01F, .seed = 3U};
PRESET material_firing material_firing_vitrified = {.soft = {1.45F, 1.12F, 0.95F, 0.3F}, .hard = {0.62F, 0.72F, 0.8F, 0.36F}, .heart = {1.9F, 1.2F, 0.95F, 1.0F},
    .heat = 0.15F, .spread = 0.3F, .drift = 0.25F, .strays = 0.06F, .flash = -0.6F, .front = 0.03F, .reach = 0.07F, .raggedness = 0.5F, .rim = -0.7F, .margin = 0.004F, .seed = 3U};

// --- [POINTING]

PRESET material_pointing material_pointing_cement = {.mortar = {.color = {0.3F, 0.27F, 0.225F, 0.2F},
    .sand = {.pale = {0.4F, 0.36F, 0.3F, 0.7F}, .dark = {0.08F, 0.075F, 0.07F, 0.85F}, .size = 0.0014F, .share = 0.45F, .proud = 0.2F, .sieves = 3U},
    .relief = 0.00025F, .pitch = 0.02F, .persistence = 0.5F, .skin = 1.0F, .mottle = 0.09F, .patch = 0.05F, .marbling = 0.75F, .roughness = 0.85F, .seed = 4U}, .smear = 0.04F, .reach = 0.005F, .raggedness = 0.6F};
PRESET material_pointing material_pointing_lime = {.mortar = {.color = {0.21F, 0.175F, 0.12F, 0.3F},
    .sand = {.pale = {0.32F, 0.27F, 0.19F, 0.7F}, .dark = {0.1F, 0.08F, 0.055F, 0.9F}, .size = 0.0022F, .share = 0.5F, .proud = 0.35F, .sieves = 3U},
    .relief = 0.002F, .pitch = 0.034F, .persistence = 0.6F, .skin = 1.0F, .mottle = 0.14F, .patch = 0.04F, .marbling = 0.75F, .roughness = 0.88F, .seed = 4U}, .smear = 0.08F, .reach = 0.014F, .raggedness = 0.6F};
PRESET material_pointing material_pointing_gritted = {.mortar = {.color = {0.63F, 0.54F, 0.44F, 0.3F},
    .sand = {.pale = {0.68F, 0.58F, 0.47F, 0.9F}, .dark = {0.16F, 0.13F, 0.1F, 0.85F}, .size = 0.0014F, .share = 0.5F, .proud = 0.15F, .sieves = 3U},
    .grit = {.pale = {0.42F, 0.33F, 0.24F, 1.0F}, .dark = {0.02F, 0.02F, 0.022F, 0.75F}, .size = 0.0042F, .share = 0.3F, .proud = 0.12F, .sieves = 3U},
    .relief = 0.0004F, .pitch = 0.012F, .persistence = 0.6F, .skin = 1.0F, .mottle = 0.05F, .patch = 0.05F, .marbling = 0.75F, .roughness = 0.9F, .seed = 4U}, .smear = 0.15F, .reach = 0.012F, .raggedness = 0.6F};

// --- [BRICK]

PRESET material_brick material_brick_extruded = {
    .units = {.cell = material_cell_third, .module = {0.25F, 0.0769F}, .cut = {1.0F, 1.0F, 1.0F, 0.0F},
        .tolerance = {.shift = {0.001F, 0.0005F}, .size = {0.001F, 0.0005F}, .tilt = {0.003F, 0.012F}, .turn = 0.0015F, .thickness = 0.0007F, .wander = 0.0002F, .reach = 0.03F, .raggedness = 0.5F, .drift = 0.001F, .span = 1.5F},
        .edge = {.width = 0.005F, .depth = 0.002F, .fullness = 1.7F, .corner = 0.002F, .breakage = 0.05F, .break_size = 0.004F, .break_slope = 0.35F, .break_jag = 0.25F, .break_raggedness = 0.6F, .break_halvings = 2U},
        .joint = {.width = {0.01F, 0.01F}, .recess = 0.0018F, .hollow = 0.0018F, .fullness = 2.0F, .shed = 1.5708F, .feather = 2.0F}, .turns = 2U, .seed = 5U},
    .clay = material_clay_buff, .forming = material_forming_extruded, .firing = material_firing_even, .pointing = material_pointing_cement};
PRESET material_brick material_brick_dragged = {
    .units = {.cell = material_cell_running, .module = {0.247F, 0.0795F}, .cut = {1.0F, 1.0F, 1.0F, 0.0F},
        .tolerance = {.shift = {0.0012F, 0.0006F}, .size = {0.001F, 0.0005F}, .tilt = {0.004F, 0.014F}, .turn = 0.002F, .thickness = 0.0008F, .wander = 0.0003F, .reach = 0.02F, .raggedness = 0.5F, .drift = 0.001F, .span = 1.5F},
        .edge = {.width = 0.0012F, .depth = 0.001F, .fullness = 1.5F, .corner = 0.001F, .breakage = 0.12F, .break_size = 0.003F, .break_slope = 0.35F, .break_jag = 0.3F, .break_raggedness = 0.6F, .break_halvings = 2U},
        .joint = {.width = {0.0105F, 0.0095F}, .recess = 0.001F, .hollow = 0.0012F, .fullness = 2.0F, .shed = 1.5708F, .feather = 1.5F}, .turns = 2U, .seed = 5U},
    .clay = {.color = {0.112F, 0.028F, 0.0142F, 0.1F},
        .sand = {.pale = {0.17F, 0.05F, 0.03F, 0.5F}, .dark = {0.06F, 0.016F, 0.01F, 0.75F}, .size = 0.0007F, .share = 0.15F, .proud = 0.15F, .sieves = 2U},
        .grit = {.pale = {0.35F, 0.2F, 0.13F, 0.9F}, .dark = {0.05F, 0.02F, 0.015F, 0.75F}, .size = 0.0014F, .share = 0.002F, .proud = 0.1F, .sieves = 2U},
        .relief = 0.0006F, .pitch = 0.01F, .persistence = 0.55F, .skin = 0.12F, .mottle = 0.05F, .patch = 0.04F, .marbling = 0.75F, .roughness = 0.7F, .seed = 1U},
    .forming = material_forming_dragged, .firing = material_firing_even, .pointing = material_pointing_cement};
PRESET material_brick material_brick_wirecut = {
    .units = {.cell = material_cell_running, .module = {0.28F, 0.0992F}, .cut = {1.0F, 1.0F, 1.0F, 0.0F},
        .tolerance = {.shift = {0.0015F, 0.0008F}, .size = {0.0018F, 0.0008F}, .tilt = {0.006F, 0.018F}, .turn = 0.002F, .thickness = 0.0009F, .wander = 0.0004F, .reach = 0.03F, .raggedness = 0.5F, .drift = 0.0015F, .span = 1.5F},
        .edge = {.width = 0.0025F, .depth = 0.0018F, .fullness = 2.0F, .corner = 0.002F, .breakage = 0.12F, .break_size = 0.005F, .break_slope = 0.4F, .break_jag = 0.25F, .break_raggedness = 0.6F, .break_halvings = 3U},
        .joint = {.width = {0.0105F, 0.0105F}, .recess = 0.0015F, .hollow = 0.0018F, .fullness = 2.0F, .shed = 1.5708F, .feather = 1.2F}, .turns = 2U, .seed = 5U},
    .clay = material_clay_ironstone, .forming = material_forming_wirecut,
    .firing = {.soft = {1.1F, 1.22F, 1.45F, 0.15F}, .hard = {0.92F, 0.76F, 0.55F, 0.6F}, .heart = {1.0F, 0.95F, 0.9F, 1.0F},
        .spread = 0.3F, .drift = 0.4F, .strays = 0.02F, .flash = 0.5F, .front = 0.06F, .reach = 0.07F, .raggedness = 0.5F, .rim = 0.1F, .margin = 0.004F, .seed = 3U},
    .pointing = {.mortar = {.color = {0.27F, 0.255F, 0.235F, 0.2F},
        .sand = {.pale = {0.38F, 0.36F, 0.32F, 0.6F}, .dark = {0.13F, 0.125F, 0.12F, 0.85F}, .size = 0.0012F, .share = 0.4F, .proud = 0.2F, .sieves = 3U},
        .relief = 0.0003F, .pitch = 0.012F, .persistence = 0.6F, .skin = 1.0F, .mottle = 0.08F, .patch = 0.05F, .marbling = 0.75F, .roughness = 0.85F, .seed = 4U}, .smear = 0.04F, .reach = 0.005F, .raggedness = 0.6F}};
PRESET material_brick material_brick_waterstruck = {
    .units = {.cell = {.corners = {{0.0F, 0.0F, 0.0F}, {1.0F, 1.0F, 0.0F}}, .sides = {2U}, .repeat = {1.0F, 0.375F, 1.0F}}, .module = {0.0935F, 0.13F}, .scatter = {0.1F, 0.0F}, .cut = {1.0F, 1.0F, 1.0F, 0.0F},
        .tolerance = {.shift = {0.001F, 0.0008F}, .size = {0.0012F, 0.0012F}, .tilt = {0.03F, 0.02F}, .turn = 0.01F, .thickness = 0.0022F, .wander = 0.0007F, .reach = 0.06F, .raggedness = 0.5F, .drift = 0.002F, .span = 1.0F},
        .edge = {.width = 0.004F, .depth = 0.0028F, .fullness = 2.0F, .corner = 0.004F, .breakage = 0.1F, .break_size = 0.006F, .break_slope = 0.35F, .break_jag = 0.2F, .break_raggedness = 0.6F, .break_halvings = 2U},
        .joint = {.width = {0.0028F, 0.003F}, .recess = 0.003F, .hollow = 0.0F, .fullness = 2.0F, .shed = 1.5708F, .feather = 1.5F}, .turns = 2U, .seed = 5U},
    .clay = material_clay_terracotta, .forming = material_forming_waterstruck, .firing = material_firing_flashed,
    .pointing = {.mortar = {.color = {0.24F, 0.125F, 0.075F, 0.25F},
        .sand = {.pale = {0.36F, 0.22F, 0.14F, 0.6F}, .dark = {0.1F, 0.055F, 0.035F, 0.88F}, .size = 0.001F, .share = 0.4F, .proud = 0.2F, .sieves = 2U},
        .relief = 0.0003F, .pitch = 0.012F, .persistence = 0.6F, .skin = 1.0F, .mottle = 0.12F, .patch = 0.04F, .marbling = 0.75F, .roughness = 0.86F, .seed = 4U}, .smear = 0.08F, .reach = 0.01F, .raggedness = 0.6F}};
PRESET material_brick material_brick_molded = {
    .units = {.cell = material_cell_running, .module = {0.231F, 0.0737F}, .cut = {1.0F, 1.0F, 1.0F, 0.0F},
        .tolerance = {.shift = {0.002F, 0.0012F}, .size = {0.003F, 0.0015F}, .tilt = {0.012F, 0.018F}, .turn = 0.006F, .thickness = 0.0011F, .wander = 0.0009F, .reach = 0.04F, .raggedness = 0.5F, .drift = 0.002F, .span = 1.0F},
        .edge = {.width = 0.005F, .depth = 0.0032F, .fullness = 2.0F, .corner = 0.006F, .breakage = 0.15F, .break_size = 0.007F, .break_slope = 0.35F, .break_jag = 0.25F, .break_raggedness = 0.6F, .break_halvings = 3U},
        .joint = {.width = {0.015F, 0.016F}, .recess = 0.001F, .hollow = 0.0018F, .fullness = 2.0F, .shed = 1.5708F, .feather = 0.8F}, .turns = 2U, .seed = 5U},
    .clay = {.color = {0.315F, 0.118F, 0.06F, 0.25F},
        .sand = {.pale = {0.42F, 0.2F, 0.12F, 0.4F}, .dark = {0.14F, 0.05F, 0.03F, 0.85F}, .size = 0.0008F, .share = 0.2F, .proud = 0.25F, .sieves = 2U},
        .grit = {.pale = {0.55F, 0.42F, 0.3F, 0.9F}, .dark = {0.05F, 0.025F, 0.02F, 0.8F}, .size = 0.002F, .share = 0.004F, .proud = 0.1F, .sieves = 2U},
        .relief = 0.0005F, .pitch = 0.012F, .persistence = 0.55F, .skin = 0.4F, .mottle = 0.08F, .patch = 0.05F, .marbling = 0.75F, .roughness = 0.82F, .seed = 1U},
    .forming = material_forming_molded,
    .firing = {.soft = {1.12F, 1.22F, 1.25F, 0.2F}, .hard = {0.55F, 0.82F, 1.0F, 0.72F}, .heart = {1.0F, 0.95F, 0.95F, 1.0F},
        .spread = 0.3F, .drift = 0.2F, .strays = 0.06F, .flash = 0.4F, .front = 0.05F, .reach = 0.12F, .raggedness = 0.5F, .rim = -0.2F, .margin = 0.008F, .seed = 3U},
    .pointing = {.mortar = {.color = {0.215F, 0.185F, 0.145F, 0.25F},
        .sand = {.pale = {0.3F, 0.26F, 0.21F, 0.6F}, .dark = {0.07F, 0.06F, 0.05F, 0.88F}, .size = 0.0012F, .share = 0.5F, .proud = 0.25F, .sieves = 3U},
        .relief = 0.0005F, .pitch = 0.014F, .persistence = 0.6F, .skin = 1.0F, .mottle = 0.16F, .patch = 0.05F, .marbling = 0.75F, .roughness = 0.88F, .seed = 4U}, .smear = 0.15F, .reach = 0.012F, .raggedness = 0.6F}};
PRESET material_brick material_brick_sandfaced = {
    .units = {.cell = material_cell_flemish, .module = {0.2617F, 0.0802F}, .scatter = {0.03F, 0.0F}, .cut = {1.0F, 1.0F, 1.0F, 0.0F},
        .tolerance = {.shift = {0.0016F, 0.0011F}, .size = {0.003F, 0.0009F}, .tilt = {0.02F, 0.03F}, .turn = 0.0045F, .thickness = 0.0011F, .wander = 0.0009F, .reach = 0.045F, .raggedness = 0.58F, .drift = 0.0015F, .span = 1.0F},
        .edge = {.width = 0.0022F, .depth = 0.0016F, .fullness = 2.0F, .corner = 0.0035F, .breakage = 0.14F, .break_size = 0.012F, .break_slope = 0.4F, .break_jag = 0.25F, .break_raggedness = 0.6F, .break_halvings = 3U},
        .joint = {.width = {0.0117F, 0.0117F}, .recess = 0.0012F, .hollow = 0.0014F, .fullness = 2.0F, .shed = 1.5708F, .missing = 0.04F, .cavity = 0.012F, .feather = 1.5F}, .turns = 2U, .seed = 5U},
    .clay = {.color = {0.15F, 0.05F, 0.026F, 0.22F},
        .sand = {.pale = {0.24F, 0.1F, 0.06F, 0.5F}, .dark = {0.06F, 0.022F, 0.014F, 0.82F}, .size = 0.0009F, .share = 0.2F, .proud = 0.25F, .sieves = 2U},
        .grit = {.pale = {0.42F, 0.3F, 0.2F, 0.9F}, .dark = {0.03F, 0.016F, 0.012F, 0.8F}, .size = 0.0022F, .share = 0.006F, .proud = 0.1F, .sieves = 2U},
        .relief = 0.0005F, .pitch = 0.01F, .persistence = 0.62F, .skin = 0.5F, .mottle = 0.1F, .patch = 0.05F, .marbling = 0.75F, .roughness = 0.785F, .seed = 1U},
    .forming = material_forming_sandfaced,
    .firing = {.soft = {1.22F, 1.3F, 1.3F, 0.06F}, .hard = {0.6F, 0.75F, 0.85F, 0.76F}, .heart = {1.15F, 1.05F, 1.0F, 1.0F},
        .spread = 0.16F, .drift = 0.24F, .strays = 0.05F, .flash = 0.9F, .front = 0.03F, .reach = 0.08F, .raggedness = 0.5F, .rim = 0.35F, .margin = 0.0015F, .seed = 3U},
    .pointing = {.mortar = {.color = {0.27F, 0.225F, 0.17F, 0.25F},
        .sand = {.pale = {0.38F, 0.32F, 0.25F, 0.7F}, .dark = {0.1F, 0.08F, 0.06F, 0.88F}, .size = 0.0017F, .share = 0.55F, .proud = 0.35F, .sieves = 3U},
        .relief = 0.0008F, .pitch = 0.016F, .persistence = 0.6F, .skin = 1.0F, .mottle = 0.14F, .patch = 0.05F, .marbling = 0.75F, .roughness = 0.83F, .seed = 4U}, .smear = 0.05F, .reach = 0.012F, .raggedness = 0.6F}};
PRESET material_brick material_brick_handmade = {
    .units = {.cell = material_cell_flemish, .module = {0.238F, 0.0833F}, .cut = {1.0F, 1.0F, 1.0F, 0.0F},
        .tolerance = {.shift = {0.003F, 0.0015F}, .size = {0.004F, 0.002F}, .tilt = {0.02F, 0.03F}, .turn = 0.008F, .thickness = 0.002F, .wander = 0.0012F, .reach = 0.05F, .raggedness = 0.5F, .drift = 0.003F, .span = 1.0F},
        .edge = {.width = 0.004F, .depth = 0.003F, .fullness = 2.0F, .corner = 0.005F, .breakage = 0.25F, .break_size = 0.009F, .break_slope = 0.45F, .break_jag = 0.25F, .break_raggedness = 0.6F, .break_halvings = 3U},
        .joint = {.width = {0.013F, 0.013F}, .recess = 0.0005F, .fullness = 2.0F, .shed = 1.5708F, .missing = 0.05F, .cavity = 0.015F, .feather = 0.8F}, .turns = 2U, .seed = 5U},
    .clay = material_clay_red, .forming = material_forming_handmade, .firing = material_firing_clamp, .pointing = material_pointing_lime};
PRESET material_brick material_brick_pressed = {
    .units = {.cell = material_cell_running, .module = {0.208F, 0.0697F}, .cut = {1.0F, 1.0F, 1.0F, 0.0F},
        .tolerance = {.shift = {0.0008F, 0.0004F}, .size = {0.0006F, 0.0003F}, .tilt = {0.004F, 0.01F}, .turn = 0.001F, .thickness = 0.0005F, .wander = 0.00015F, .reach = 0.03F, .raggedness = 0.5F, .drift = 0.0008F, .span = 2.0F},
        .edge = {.width = 0.001F, .depth = 0.0008F, .fullness = 2.0F, .corner = 0.001F, .breakage = 0.05F, .break_size = 0.003F, .break_slope = 0.4F, .break_jag = 0.25F, .break_raggedness = 0.6F, .break_halvings = 2U},
        .joint = {.width = {0.0085F, 0.009F}, .recess = 0.002F, .hollow = 0.0008F, .fullness = 2.0F, .shed = 1.5708F, .feather = 3.0F}, .turns = 2U, .seed = 5U},
    .clay = material_clay_shale, .forming = material_forming_pressed, .firing = material_firing_even, .pointing = material_pointing_cement};
PRESET material_brick material_brick_clinker = {
    .units = {.cell = material_cell_english, .module = {0.235F, 0.0826F}, .cut = {1.0F, 1.0F, 1.0F, 0.0F},
        .tolerance = {.shift = {0.0025F, 0.0012F}, .size = {0.003F, 0.002F}, .tilt = {0.02F, 0.03F}, .turn = 0.008F, .thickness = 0.002F, .wander = 0.0011F, .reach = 0.05F, .raggedness = 0.5F, .drift = 0.002F, .span = 1.0F},
        .edge = {.width = 0.006F, .depth = 0.004F, .fullness = 2.0F, .corner = 0.007F, .breakage = 0.18F, .break_size = 0.01F, .break_slope = 0.4F, .break_jag = 0.25F, .break_raggedness = 0.6F, .break_halvings = 3U},
        .joint = {.width = {0.014F, 0.016F}, .recess = 0.008F, .fullness = 2.0F, .shed = 1.5708F, .feather = 1.5F}, .turns = 2U, .seed = 5U},
    .clay = {.color = {0.05F, 0.041F, 0.038F, 0.03F},
        .sand = {.pale = {0.09F, 0.065F, 0.055F, 0.5F}, .dark = {0.02F, 0.016F, 0.015F, 0.5F}, .size = 0.001F, .share = 0.15F, .proud = 0.2F, .sieves = 2U},
        .grit = {.pale = {0.16F, 0.1F, 0.07F, 0.9F}, .dark = {0.012F, 0.01F, 0.012F, 0.15F}, .size = 0.004F, .share = 0.025F, .proud = 0.2F, .sieves = 3U},
        .relief = 0.0005F, .pitch = 0.014F, .persistence = 0.5F, .skin = 0.45F, .mottle = 0.16F, .patch = 0.04F, .marbling = 0.75F, .roughness = 0.62F, .seed = 1U},
    .forming = material_forming_waterstruck, .firing = material_firing_vitrified,
    .pointing = {.mortar = {.color = {0.04F, 0.038F, 0.036F, 0.25F},
        .sand = {.pale = {0.07F, 0.066F, 0.06F, 0.6F}, .dark = {0.015F, 0.014F, 0.014F, 0.9F}, .size = 0.0016F, .share = 0.45F, .proud = 0.3F, .sieves = 3U},
        .relief = 0.0009F, .pitch = 0.02F, .persistence = 0.6F, .skin = 1.0F, .mottle = 0.12F, .patch = 0.04F, .marbling = 0.75F, .roughness = 0.9F, .seed = 4U}, .smear = 0.1F, .reach = 0.004F, .raggedness = 0.6F}};
PRESET material_brick material_brick_reclaimed = {
    .units = {.cell = material_cell_running, .module = {0.17F, 0.067F}, .scatter = {0.32F, 0.0F}, .cut = {1.0F, 1.0F, 1.0F, 0.0F},
        .tolerance = {.shift = {0.005F, 0.003F}, .size = {0.008F, 0.005F}, .tilt = {0.02F, 0.03F}, .turn = 0.025F, .thickness = 0.0015F, .wander = 0.0024F, .reach = 0.06F, .raggedness = 0.5F, .drift = 0.004F, .span = 0.8F},
        .edge = {.width = 0.004F, .depth = 0.003F, .fullness = 2.0F, .corner = 0.009F, .breakage = 0.35F, .break_size = 0.013F, .break_slope = 0.3F, .break_jag = 0.2F, .break_raggedness = 0.6F, .break_halvings = 3U},
        .joint = {.width = {0.024F, 0.024F}, .recess = 0.0005F, .fullness = 2.0F, .shed = 1.5708F, .feather = 0.5F}, .turns = 2U, .seed = 5U},
    .clay = {.color = {0.38F, 0.165F, 0.072F, 0.3F},
        .sand = {.pale = {0.55F, 0.36F, 0.22F, 0.6F}, .dark = {0.16F, 0.07F, 0.035F, 0.9F}, .size = 0.0012F, .share = 0.25F, .proud = 0.25F, .sieves = 2U},
        .grit = {.pale = {0.65F, 0.5F, 0.34F, 0.9F}, .dark = {0.08F, 0.045F, 0.03F, 0.85F}, .size = 0.0045F, .share = 0.02F, .proud = 0.1F, .sieves = 3U},
        .relief = 0.0008F, .pitch = 0.016F, .persistence = 0.6F, .skin = 0.7F, .mottle = 0.13F, .patch = 0.03F, .marbling = 0.75F, .roughness = 0.88F, .seed = 1U},
    .forming = material_forming_handmade,
    .firing = {.soft = {1.08F, 1.7F, 2.1F, 0.1F}, .hard = {0.85F, 0.62F, 0.5F, 0.8F}, .heart = {1.0F, 1.0F, 1.0F, 1.0F},
        .spread = 0.55F, .drift = 0.2F, .strays = 0.04F, .flash = 0.4F, .front = 0.04F, .reach = 0.1F, .raggedness = 0.5F, .rim = 0.0F, .margin = 0.008F, .seed = 3U},
    .pointing = material_pointing_gritted};
PRESET material_brick material_brick_tumbled = {
    .units = {.cell = material_cell_flemish, .module = {0.2F, 0.066F}, .scatter = {0.1F, 0.0F}, .cut = {1.0F, 1.0F, 1.0F, 0.0F},
        .tolerance = {.shift = {0.004F, 0.0025F}, .size = {0.008F, 0.004F}, .tilt = {0.035F, 0.045F}, .turn = 0.035F, .thickness = 0.0042F, .wander = 0.0019F, .reach = 0.05F, .raggedness = 0.5F, .drift = 0.005F, .span = 0.8F},
        .edge = {.width = 0.013F, .depth = 0.009F, .fullness = 2.0F, .corner = 0.014F, .breakage = 0.5F, .break_size = 0.026F, .break_slope = 0.32F, .break_jag = 0.22F, .break_raggedness = 0.6F, .break_halvings = 3U},
        .joint = {.width = {0.014F, 0.014F}, .recess = 0.012F, .hollow = 0.003F, .fullness = 2.0F, .shed = 1.5708F, .missing = 0.1F, .cavity = 0.02F, .feather = 0.8F}, .turns = 2U, .seed = 5U},
    .clay = {.color = {0.23F, 0.092F, 0.048F, 0.32F},
        .sand = {.pale = {0.48F, 0.26F, 0.15F, 0.6F}, .dark = {0.09F, 0.035F, 0.02F, 0.9F}, .size = 0.0014F, .share = 0.28F, .proud = 0.3F, .sieves = 2U},
        .grit = {.pale = {0.6F, 0.45F, 0.32F, 0.9F}, .dark = {0.04F, 0.025F, 0.02F, 0.85F}, .size = 0.005F, .share = 0.03F, .proud = 0.12F, .sieves = 3U},
        .relief = 0.0016F, .pitch = 0.035F, .persistence = 0.55F, .skin = 0.8F, .mottle = 0.3F, .patch = 0.045F, .marbling = 0.75F, .roughness = 0.9F, .seed = 1U},
    .forming = material_forming_handmade,
    .firing = {.soft = {1.75F, 1.8F, 1.85F, 0.35F}, .hard = {0.4F, 0.5F, 0.58F, 0.75F}, .heart = {1.15F, 1.0F, 0.9F, 1.0F},
        .spread = 0.45F, .drift = 0.35F, .strays = 0.05F, .flash = 0.6F, .front = 0.03F, .reach = 0.07F, .raggedness = 0.5F, .rim = 0.25F, .margin = 0.008F, .seed = 3U},
    .pointing = {.mortar = {.color = {0.33F, 0.265F, 0.195F, 0.3F},
        .sand = {.pale = {0.4F, 0.32F, 0.23F, 0.7F}, .dark = {0.08F, 0.055F, 0.04F, 0.9F}, .size = 0.0022F, .share = 0.5F, .proud = 0.35F, .sieves = 3U},
        .relief = 0.0014F, .pitch = 0.024F, .persistence = 0.62F, .skin = 1.0F, .mottle = 0.18F, .patch = 0.04F, .marbling = 0.75F, .roughness = 0.9F, .seed = 4U}, .smear = 0.2F, .reach = 0.02F, .raggedness = 0.6F}};

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Speck_cover {
    float share = 0.0F;
    float tone = 0.5F;
    Dual<2> rise;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SPECKS]

static inline auto scattered(const material_iron_spots specks, const Surface_location at, const uint field) -> Speck_cover {
    constexpr float smallest = 0.5F;
    constexpr float mean_square = (1.0F + smallest + smallest * smallest) / 3.0F;
    const float share = specks.share / float(metal::max(specks.sieves, 1U));

    struct Sieve {
        Speck_cover cover;
        float size;
    };

    const auto sieved = [&](const uint level, const Sieve held) {
        const float pitch = held.size * metal::max(metal::sqrt(0.25F * M_PI_F * mean_square / share), 1.0F);
        const float seen = noise_visibility(at.footprint() / held.size);
        const float2 place = at.point.xy / pitch - 0.5F;
        const int2 corner = int2(metal::floor(place));
        const auto speck = [&](const uint index, const Speck_cover before) {
            const int2 cell = corner + int2(int(index & 1U), int(index >> 1U));
            const uint4 words = hashed(int4(cell, int(level), 7), field);
            const float4 draw = unit_draws(words);
            const float2 further = unit_draws(pcg(words)).xy;
            const float radius = 0.5F * held.size * metal::mix(smallest, 1.0F, draw.z);
            const float2 squash(1.0F, 1.0F + smallest * further.x);
            const metal::float2x2 turned = rotation(math_tau * draw.w) * (1.0F / radius);
            const float2 offset = turned * ((place - float2(cell) + 0.5F - draw.xy) * pitch) * squash;
            const float2 dx = turned * at.dx.xy * squash;
            const float2 dy = turned * at.dy.xy * squash;
            const Dual<2> x(offset.x, float2(dx.x, dy.x));
            const Dual<2> y(offset.y, float2(dx.y, dy.y));
            const Dual<2> crown = 1.0F - x * x - y * y;
            const float covered = coverage(-crown).value;
            const Dual<2> rise = max(crown, 0.0F) * (radius * specks.proud);
            const bool higher = metal::abs(rise.value) > metal::abs(before.rise.value);
            return covered > 0.0F ? Speck_cover{metal::max(before.share, covered), covered > before.share ? further.y : before.tone, higher ? rise : before.rise} : before;
        };
        const Speck_cover drawn = seen > 0.0F ? fold(0U, 4U, 1U, Speck_cover{}, speck) : Speck_cover{};
        const float lost = (1.0F - seen) * share;
        const Dual<2> mean(0.25F * lost * held.size * specks.proud, float2(0.0F), metal::float2x2(0.0F), 0.0F, 2.0F * lost * specks.proud * specks.proud);
        const float covered = lost + seen * drawn.share;
        return Sieve{{metal::max(held.cover.share, covered), seen * drawn.share > held.cover.share ? drawn.tone : held.cover.tone, held.cover.rise + drawn.rise * seen + mean}, 0.5F * held.size};
    };
    return share > 0.0F ? fold(0U, specks.sieves, 1U, Sieve{{}, specks.size}, sieved).cover : Speck_cover{};
}

static inline auto strewn(const Surface_state held, const material_iron_spots specks, const float kept, const uint field) -> Surface_state {
    const Speck_cover cover = scattered(specks, held.stock, field);
    const float hidden = kept * cover.share * specks.pale.a;
    auto surface = held.surface;
    surface.base.rgb = metal::mix(surface.base.rgb, metal::mix(specks.dark.rgb, specks.pale.rgb, cover.tone), hidden);
    surface.roughness = metal::mix(surface.roughness, specks.dark.a, hidden);
    return held.with<&Surface_state::surface>(surface).raised(cover.rise * kept);
}

// --- [BODY]

inline auto material_matrix::operator()(const Surface_state held) const -> Surface_state {
    const Dual<2> rough = ruggedness(held.stock, pitch, persistence, branch(seed, 1U)) * (relief * metal::mix(skin, 1.0F, held.wear));
    const float tone = mottle * ruggedness(held.stock, patch, marbling, branch(seed, 2U)).value;
    auto surface = dielectric_surface();
    surface.base = float4(color.rgb * metal::exp(tone), 1.0F);
    surface.diffuse_roughness = roughness;
    surface.roughness = roughness;
    const Surface_state bound = held.with<&Surface_state::surface, &Surface_state::pores>(surface, color.a).raised(rough);
    return strewn(strewn(bound, sand, 1.0F, branch(seed, 3U)), grit, 1.0F, branch(seed, 4U));
}

// --- [FORMING]

inline auto material_forming::operator()(const Surface_state held) const -> Surface_state {
    const float formed = 1.0F - held.wear;
    const Strand_guide face = straight_guide(held.stock, 0.0F);
    const auto drawn = [&](const material_strands strands, const uint stream) {
        const Dual<2> stray = ruggedness(held.stock, strands.length, raggedness, branch(stream, 1U)) * tear;
        const Strand_sample mark = strands(face.steered(stray));
        return Strand_sample{mark.height * exp(undulation(held.stock, strands.length, branch(stream, 2U))), mark.spread, mark.clear, mark.tangent, mark.place, mark.order, mark.element};
    };
    const auto split = [&] {
        const Dual<2> field = ruggedness(held.stock, farthest_deviation * reach, raggedness, branch(seed, 4U));
        const float pixel = held.stock.footprint();
        const Dual<2> distance = field * (pixel / metal::max(metal::length(field.slope), pixel / (farthest_deviation * reach)));
        return swept([width = gape](const float at) { return metal::min(farthest_deviation * (metal::abs(at) - 0.5F * width), 0.0F); }, distance);
    };
    const bool broke = unit_draws(int4(int(held.element), 1, 0, 0), seed).x < cracked;
    const Strand_sample tooled = (marks.density > 0.0F ? drawn(marks, marks.seed) : empty_strands()) + (creases.density > 0.0F ? drawn(creases, creases.seed) : empty_strands());
    const Dual<2> skin = undulation(held.stock, reach, branch(seed, 1U)) * swell + tooled.height * formed + (broke ? split() : Dual<2>());
    const Surface_state shaped = held.with<&Surface_state::surface>(roughened(held.surface, tooled.spread * formed, held.stock)).raised(skin);
    const float patch = formed * metal::smoothstep(-1.0F, 1.0F, ruggedness(held.stock, reach, raggedness, branch(seed, 5U)).value);
    return strewn(strewn(shaped, pores, patch, branch(seed, 2U)), sand, patch, branch(seed, 3U));
}

// --- [FIRING]

inline auto material_firing::operator()(const Surface_state held) const -> Surface_state {
    const float4 draw = unit_draws(int4(int(held.element), 0, 0, 0), seed);
    const float2 kiln = normal_quantile(draw.xy);
    const float between = spread * kiln.x + float(draw.z < strays);
    const float across = drift * ruggedness(held.stock, reach, raggedness, branch(seed, 1U)).value;
    const auto licked = [&] { return flash * metal::smoothstep(0.0F, front, reach * (ruggedness(held.stock, reach, raggedness, branch(seed, 2U)).value + kiln.y)); };
    const auto scorched = [&] { return rim * metal::exp(metal::min(held.edge.value, 0.0F) / margin + undulation(held.stock, farthest_deviation * margin, branch(seed, 3U)).value); };
    const float skinned = (draw.w < soft.a ? licked() : 0.0F) + (rim != 0.0F && held.edge.value > -2.0F * farthest_deviation * margin ? scorched() : 0.0F);
    const float hotter = metal::clamp(heat + between + across + skinned * (1.0F - held.wear), -1.0F, 1.0F);
    const float3 cool = metal::log(metal::max(soft.rgb, FLT_MIN));
    const float3 hot = metal::log(metal::max(hard.rgb, FLT_MIN));
    const float3 tint = metal::exp(0.5F * hotter * (hot - cool + hotter * (hot + cool)));
    const float sintered = metal::max(hotter, 0.0F) * (1.0F - held.wear);
    auto surface = held.surface;
    surface.base.rgb *= tint * metal::mix(float3(1.0F), heart.rgb, held.wear * heart.a);
    surface.roughness = metal::mix(surface.roughness, hard.a, sintered);
    return held.with<&Surface_state::surface, &Surface_state::pores>(surface, held.pores * (1.0F - sintered));
}

// --- [WALL]

inline auto material_brick::operator()(const Surface_state held) const -> Surface_state {
    const Laid_unit unit = units.laid(held);
    const float crest = farthest_deviation * (pointing.mortar.relief + clay.relief + forming.swell) + pointing.mortar.sand.size + metal::abs(forming.marks.depth) + metal::abs(forming.creases.depth);
    const float above = unit.state.height.value - held.height.value - unit.joint.value;
    const auto burned = [&] { return unit.state.with<&Surface_state::constituent>(uint(material_brick_clay)) >> clay >> forming >> firing; };
    const auto pointed = [&] { return unit.bed.with<&Surface_state::constituent>(uint(material_brick_mortar)) >> pointing.mortar; };
    const auto stained = [&] {
        const Surface_state unit_face = burned();
        const float behind = metal::max(-unit.state.edge.value, 0.0F) / pointing.reach;
        const float bare = normal_quantile(1.0F - metal::clamp(pointing.smear, FLT_EPSILON, 1.0F - FLT_EPSILON));
        const auto film = [&] {
            const float thickness = metal::max(ruggedness(unit.state.stock, 2.0F * pointing.reach, pointing.raggedness, branch(pointing.mortar.seed, 5U)).value - bare - behind, 0.0F);
            const auto spilled = [&] {
                const float share = 1.0F - metal::exp(-farthest_deviation * thickness);
                const Surface_state filling = pointed();
                return blended(unit_face, filling.raised(unit_face.height - filling.height + share * pointing.mortar.sand.size), share);
            };
            return thickness > 0.0F ? spilled() : unit_face;
        };
        return pointing.smear > 0.0F && behind < farthest_deviation - bare ? film() : unit_face;
    };
    return above > crest ? stained() : above < -crest ? unit.filled(unit.state, pointed()) : unit.filled(stained(), pointed());
}

#endif
