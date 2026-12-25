#pragma once

#include "../../shading/primitives.h"
#include "../layouts/joints.h"
#include "../layouts/units.h"
#include "../stage.h"
#include "../structure/fractures.h"
#include "../structure/strands.h"
#include "log.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_gouging {
    float length PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Distance along a cut before the blade meets the next") USUAL(0.02F, 10.0F);
    float width PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between cuts beside each other") USUAL(0.0008F, 0.05F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth of a cut under the ridge it leaves, 0 for none") USUAL(0.0F, 0.002F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of places and depths of the cuts from even ones");
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of a cut from the length of the board");
    float arc PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Radius a round blade swings its cuts on, 0 for straight ones");
} material_gouging;

typedef struct material_tooling {
    material_gouging blade MEANING("Hollows the blade left, neighbors meeting in a sharp ridge");
    material_gouging feed MEANING("Finer marks of teeth or knives as the board moved past them");
    material_strands scratches MEANING("Scratches of grit or wire along the board");
    float erosion PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth a brush tears out of the softest wood") USUAL(0.0F, 0.001F);
    float fuzz PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way to a matte face that torn fibers take it") USUAL(0.0F, 0.4F);
} material_tooling;

typedef struct material_charring {
    packed_float3 color COLOR("Color of charcoal, linear Rec.709");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of charcoal") USUAL(0.4F, 0.8F);
    material_fractures cracks MEANING("Cracks that open as the skin burns and shrinks");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height burnt from the softest wood") USUAL(0.0002F, 0.003F);
    float degree PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the wood burnt to charcoal, the dense wood burning last");
    float crown PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height a scale of charcoal rises above the cracks around it") USUAL(0.0F, 0.002F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Distance from a crack over which it rises") USUAL(0.001F, 0.01F);
} material_charring;

typedef struct material_greying {
    packed_float3 color COLOR("Color of cellulose that sun and rain leave behind");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of its loose fibers") USUAL(0.6F, 1.0F);
    packed_float3 mildew COLOR("Color of the mildew in open wood");
    float mildew_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the wood mildew takes");
    material_rays checks MEANING("Cracks that open along the rays as the face dries, on fresh wood too");
    float degree PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the color sun and rain took, soft wood giving it up first");
    float erosion PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth washed out of the softest wood, the grain standing up as ridges") USUAL(0.0F, 0.002F);
    float opening PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Depth of a check over its width") USUAL(1.0F, 10.0F);
    float patch PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Width of a place the weather reached more or less") USUAL(0.02F, 1.0F);
    float patch_length PARAMETER(parameter_unit_one, 0.1F, 100.0F, "Length of such a place along the stem over its width") USUAL(1.0F, 10.0F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of the weather between those places, soft wood taking more of it");
} material_greying;

typedef struct material_oiling {
    packed_float3 tint COLOR("Color light keeps on one pass through the oil in wood of half its volume, linear Rec.709");
    packed_float3 filler COLOR("Color of the lime, wax or stain rubbed into the pores");
    float filling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the depth of the pores it fills");
    float veil PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of hollow wood the same pigment covers, dense wood staying bare") USUAL(0.0F, 0.7F);
    float uptake PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the hollow volume the oil fills, the walls of an open pore drinking first");
    float deepening PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Extra absorption of hollow wood once oil stops it from scattering") USUAL(0.3F, 1.5F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the skin rubbed oil leaves") USUAL(0.2F, 0.5F);
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light it reflects in a second, wider lobe") USUAL(0.4F, 0.9F);
    float haze_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of that lobe, from the first at 0 to matte at 1");
} material_oiling;

typedef struct ROLE(substance, 1.0F) material_timber {
    material_units boards MEANING("Layout of the boards, a size of 0 leaving one face");
    material_joint profile MEANING("Section of what gathers between them");
    material_sawing sawing;
    material_log wood;
    material_tooling tooling;
    material_charring charring;
    material_greying greying;
    material_oiling oiling;
    packed_float3 joint COLOR("Color of what gathers between the boards");
    float joint_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of what gathers there");
    float opening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the space between the boards that opens to what lies behind them");
    float rind_thickness PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Bark left on the stem, the board ending past it where the stem does, 0 for boards cut square") USUAL(0.0F, 0.03F);
    packed_float3 rind COLOR("Color of that bark, linear Rec.709");
    float rind_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of that bark");
    STAGE
} material_timber;

// --- [VALUES] --------------------------------------------------------------------------

// --- [CUTS]

PRESET material_sawing material_sawing_plain = {.distance = 0.12F, .stem_scatter = 3.0F, .face_scatter = 0.16F, .pith_scatter = 0.16F, .turn_scatter = 6.2832F, .seed = 3U};
PRESET material_sawing material_sawing_rift = {.distance = 0.19F, .angle = 0.785F, .stem_scatter = 3.0F, .face_scatter = 0.06F, .pith_scatter = 0.1F, .turn_scatter = 6.2832F, .seed = 3U};
PRESET material_sawing material_sawing_quarter = {.distance = 0.14F, .angle = 1.5708F, .stem_scatter = 3.0F, .face_scatter = 0.02F, .pith_scatter = 0.06F, .turn_scatter = 6.2832F, .seed = 3U};
PRESET material_sawing material_sawing_end = {.distance = 0.08F, .pitch = 1.5708F, .stem_scatter = 3.0F, .face_scatter = 0.1F, .pith_scatter = 0.1F, .turn_scatter = 6.2832F, .seed = 3U};
PRESET material_sawing material_sawing_center = {.seed = 3U};
PRESET material_sawing material_sawing_crown_book = {.leaf = {2.6F, 0.19F}, .distance = 0.11F, .feed = 0.0006F, .match = material_match_book, .seed = 3U};
PRESET material_sawing material_sawing_crown_slip = {.leaf = {2.6F, 0.19F}, .distance = 0.11F, .feed = 0.0006F, .match = material_match_slip, .seed = 3U};
PRESET material_sawing material_sawing_crown_box = {.leaf = {0.45F, 0.35F}, .distance = 0.16F, .feed = 0.0006F, .match = material_match_box, .seed = 3U};
PRESET material_sawing material_sawing_crown_random = {.leaf = {2.6F, 0.15F}, .distance = 0.12F, .stem_scatter = 3.0F, .face_scatter = 0.16F, .pith_scatter = 0.16F, .turn_scatter = 6.2832F, .match = material_match_random, .seed = 3U};
PRESET material_sawing material_sawing_crown_diagonal = {.leaf = {0.3F, 0.3F}, .distance = 0.11F, .heading = 0.7854F, .feed = 0.0006F, .match = material_match_box, .seed = 3U};
PRESET material_sawing material_sawing_continuous = {.distance = 0.12F, .match = material_match_continuous, .seed = 3U};
PRESET material_sawing material_sawing_half_round = {.leaf = {2.6F, 0.3F}, .distance = 0.16F, .arc = 3.0F, .feed = 0.0006F, .match = material_match_book, .seed = 3U};
PRESET material_sawing material_sawing_round = {.leaf = {0.45F, 0.45F}, .pitch = 1.5708F, .stem_scatter = 3.0F, .turn_scatter = 6.2832F, .match = material_match_random, .seed = 3U};
PRESET material_sawing material_sawing_rotary = {.distance = 0.14F, .arc = 7.1429F, .feed = 0.0015F, .seed = 3U};
PRESET material_sawing material_sawing_laminated = {.distance = 0.12F, .crossing = 0.5F, .stem_scatter = 3.0F, .face_scatter = 0.16F, .pith_scatter = 0.16F, .turn_scatter = 6.2832F, .seed = 3U};

// --- [TOOLS]

PRESET material_tooling material_tooling_planed = {.feed = {.length = 0.4F, .width = 0.0016F, .depth = 0.0000025F, .spread = 0.3F, .angle = 1.5708F}};
PRESET material_tooling material_tooling_sanded = {
    .scratches = {.length = 0.012F, .length_spread = 1.0F, .width = 0.00009F, .width_spread = 0.8F, .depth = -0.000004F, .depth_spread = 0.8F, .orientation_spread = 0.06F, .density = 0.7F, .taper = 0.8F, .displaced = 0.3F, .seed = 21U}};
PRESET material_tooling material_tooling_bandsawn = {.feed = {.length = 3.0F, .width = 0.0022F, .depth = 0.00016F, .spread = 0.9F, .angle = 1.53F}, .erosion = 0.00004F, .fuzz = 0.35F};
PRESET material_tooling material_tooling_circular_sawn = {.feed = {.length = 6.0F, .width = 0.0045F, .depth = 0.00035F, .spread = 0.9F, .angle = 1.5708F, .arc = 0.45F}, .erosion = 0.00005F, .fuzz = 0.35F};
PRESET material_tooling material_tooling_brushed = {
    .scratches = {.length = 0.05F, .length_spread = 1.0F, .width = 0.0003F, .width_spread = 1.0F, .depth = -0.00002F, .depth_spread = 1.0F, .orientation_spread = 0.02F, .density = 0.4F, .taper = 0.8F, .displaced = 0.2F, .seed = 22U}, .erosion = 0.00012F, .fuzz = 0.05F};
PRESET material_tooling material_tooling_scraped = {.blade = {.length = 0.28F, .width = 0.036F, .depth = 0.0007F, .spread = 0.9F}, .erosion = 0.00005F};
PRESET material_tooling material_tooling_carved = {.blade = {.length = 0.052F, .width = 0.024F, .depth = 0.0028F, .spread = 0.7F, .angle = 0.12F}};
PRESET material_tooling material_tooling_fluted = {.blade = {.length = 0.6F, .width = 0.045F, .depth = 0.004F, .spread = 0.9F, .angle = 0.04F}};
PRESET material_tooling material_tooling_chiseled = {.blade = {.length = 0.078F, .width = 0.032F, .depth = 0.0045F, .spread = 0.8F, .angle = 0.08F}};
PRESET material_tooling material_tooling_hammered = {.blade = {.length = 0.012F, .width = 0.012F, .depth = 0.00045F, .spread = 1.0F}};

// --- [AGES]

PRESET material_charring material_charring_alligator = {.color = {0.012F, 0.0115F, 0.011F}, .roughness = 0.55F,
    .cracks = {.walls = {.amplitude = 0.0012F, .reach = 0.012F, .hurst = 0.8F}, .across = 0.075F, .along = 0.09F, .turn = 0.12F, .spread = 0.7F, .bend = 0.2F, .share = 1.0F, .aperture = 0.0022F, .aperture_spread = 0.4F, .scaling = 0.5F, .zone = 0.3F, .divisions = 6U, .division = 1.0F, .rounding = 0.04F, .curl_reach = 0.01F, .ratio = 0.5F, .taper = 0.5F, .segment = 1.0F, .seed = 31U},
    .depth = 0.0012F, .degree = 1.0F, .crown = 0.0011F, .reach = 0.004F};
PRESET material_charring material_charring_brushed = {.color = {0.014F, 0.013F, 0.0125F}, .roughness = 0.6F, .depth = 0.0009F, .degree = 0.82F};
PRESET material_greying material_greying_silver MEANING("Color of spruce after a year outdoors, Maderas 19(2) 2017") = {.color = {0.239F, 0.217F, 0.193F}, .roughness = 0.82F, .mildew = {0.045F, 0.043F, 0.040F}, .mildew_share = 0.3F,
    .checks = {.pitch = 0.05F, .height = 0.019F, .width = 0.0009F, .spread = 1.0F}, .degree = 0.94F, .erosion = 0.0007F, .opening = 4.0F, .patch = 0.08F, .patch_length = 4.0F, .unevenness = 0.35F};
PRESET material_greying material_greying_fresh MEANING("Color of larch after a year outdoors, Maderas 19(2) 2017") = {.color = {0.197F, 0.172F, 0.155F}, .roughness = 0.7F, .mildew = {0.06F, 0.05F, 0.04F}, .mildew_share = 0.05F,
    .checks = {.pitch = 0.1F, .height = 0.018F, .width = 0.0005F, .spread = 1.0F}, .degree = 0.35F, .erosion = 0.00018F, .opening = 4.0F, .patch = 0.12F, .patch_length = 4.0F, .unevenness = 0.4F};
PRESET material_greying material_greying_seasoned MEANING("Fresh color, split along the rays by drying") = {.mildew = {0.05F, 0.035F, 0.025F}, .checks = {.pitch = 0.045F, .height = 0.16F, .width = 0.0011F, .spread = 1.4F}, .opening = 6.0F, .patch = 0.1F, .patch_length = 4.0F};
PRESET material_oiling material_oiling_linseed = {.tint = {0.97F, 0.86F, 0.66F}, .uptake = 0.8F, .deepening = 1.2F, .roughness = 0.34F, .haze = 0.75F, .haze_spread = 1.0F};
PRESET material_oiling material_oiling_hardwax = {.tint = {0.99F, 0.94F, 0.83F}, .uptake = 0.55F, .deepening = 0.9F, .roughness = 0.4F, .haze = 0.83F, .haze_spread = 1.0F};
PRESET material_oiling material_oiling_limed = {.tint = {1.0F, 0.98F, 0.94F}, .filler = {0.72F, 0.70F, 0.66F}, .filling = 0.7F, .uptake = 0.35F, .deepening = 0.5F, .roughness = 0.45F, .haze = 0.83F, .haze_spread = 1.0F};
PRESET material_oiling material_oiling_amber = {.tint = {0.76F, 0.36F, 0.13F}, .uptake = 0.8F, .deepening = 0.9F, .roughness = 0.36F, .haze = 0.75F, .haze_spread = 1.0F};
PRESET material_oiling material_oiling_honey = {.tint = {0.75F, 0.68F, 0.45F}, .uptake = 0.8F, .deepening = 0.9F, .roughness = 0.36F, .haze = 0.75F, .haze_spread = 1.0F};
PRESET material_oiling material_oiling_golden = {.tint = {0.98F, 0.64F, 0.28F}, .uptake = 0.8F, .deepening = 0.9F, .roughness = 0.36F, .haze = 0.75F, .haze_spread = 1.0F};
PRESET material_oiling material_oiling_ebonized = {.tint = {0.086F, 0.076F, 0.093F}, .uptake = 0.8F, .deepening = 0.9F, .roughness = 0.36F, .haze = 0.75F, .haze_spread = 1.0F};
PRESET material_oiling material_oiling_brown = {.tint = {0.52F, 0.45F, 0.37F}, .uptake = 0.8F, .deepening = 0.9F, .roughness = 0.36F, .haze = 0.75F, .haze_spread = 1.0F};
PRESET material_oiling material_oiling_smoked = {.tint = {0.14F, 0.14F, 0.15F}, .uptake = 0.8F, .deepening = 0.9F, .roughness = 0.36F, .haze = 0.75F, .haze_spread = 1.0F};
PRESET material_oiling material_oiling_red_brown = {.tint = {0.19F, 0.10F, 0.09F}, .uptake = 0.8F, .deepening = 0.9F, .roughness = 0.36F, .haze = 0.75F, .haze_spread = 1.0F};
PRESET material_oiling material_oiling_antique = {.tint = {0.12F, 0.05F, 0.018F}, .uptake = 0.8F, .deepening = 0.9F, .roughness = 0.36F, .haze = 0.75F, .haze_spread = 1.0F};
PRESET material_oiling material_oiling_whitened = {.tint = {0.97F, 0.97F, 0.96F}, .filler = {0.74F, 0.72F, 0.68F}, .filling = 0.5F, .veil = 0.45F, .uptake = 0.3F, .deepening = 0.9F, .roughness = 0.45F, .haze = 0.75F, .haze_spread = 1.0F};
PRESET material_oiling material_oiling_cerused = {.tint = {0.42F, 0.45F, 0.52F}, .filler = {0.62F, 0.62F, 0.62F}, .filling = 0.8F, .veil = 0.6F, .uptake = 0.6F, .deepening = 0.9F, .roughness = 0.5F, .haze = 0.75F, .haze_spread = 1.0F};

// --- [LAYOUTS]

PRESET material_tolerance material_tolerance_floor = {.tilt = {0.0F, 0.0003F}, .thickness = 0.00004F, .reach = 1.0F, .span = 10.0F};
PRESET material_edge_section material_edge_floor = {.width = 0.0012F, .depth = 0.0005F, .fullness = 1.4F};
PRESET material_joint material_joint_floor = {.recess = 0.0012F, .fullness = 2.0F, .feather = 2.0F};
PRESET material_joint material_joint_cladding = {.recess = 0.012F, .fullness = 2.0F, .feather = 4.0F};
PRESET material_units material_units_plank_floor = {.size = {1.7996F, 0.1896F}, .joint = {0.0004F, 0.0004F}, .depth = 0.003F, .cell = {.corners = {{.reach = {0.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 1.0F}}}, .parts = {{.sides = 2U}}, .along = {1.0F, 0.0F, 0.0F, 0.0F}, .up = {0.383F, 0.0F, 0.0F, 1.0F}}, .scatter = {0.1F, 0.0F}, .tolerance = material_tolerance_floor, .edge = material_edge_floor, .turns = 2U, .seed = 41U};
PRESET material_units material_units_herringbone = {.size = {0.4496F, 0.0896F}, .joint = {0.0004F, 0.0004F}, .depth = 0.003F, .cell = material_cell_herringbone, .tolerance = material_tolerance_floor, .edge = material_edge_floor, .angle = 0.7854F, .turns = 2U, .seed = 42U};
PRESET material_units material_units_basket = {.size = {0.1396F, 0.0696F}, .joint = {0.0004F, 0.0004F}, .depth = 0.003F, .cell = material_cell_basket, .tolerance = material_tolerance_floor, .edge = material_edge_floor, .turns = 2U, .seed = 43U};
PRESET material_units material_units_blocks = {.size = {0.1196F, 0.0796F}, .joint = {0.0004F, 0.0004F}, .depth = 0.003F, .cell = material_cell_running, .tolerance = material_tolerance_floor, .edge = material_edge_floor, .turns = 4U, .seed = 44U};
PRESET material_units material_units_cladding = {.size = {2.397F, 0.14F}, .joint = {0.003F, 0.005F}, .depth = 0.02F, .cell = {.corners = {{.reach = {0.0F, 0.0F, 0.0F, 0.0F}}, {.reach = {1.0F, 0.0F, 0.0F, 1.0F}}}, .parts = {{.sides = 2U}}, .along = {1.0F, 0.0F, 0.0F, 0.0F}, .up = {0.383F, 0.0F, 0.0F, 1.0F}}, .scatter = {0.1F, 0.0F},
    .tolerance = {.size = {0.0F, 0.0012F}, .tilt = {0.0F, 0.012F}, .turn = 0.0008F, .thickness = 0.0008F, .wander = 0.0004F, .reach = 0.12F, .span = 10.0F}, .edge = {.breaks = {.share = 0.15F, .size = 0.02F, .slope = 0.3F, .jag = 0.25F, .raggedness = 0.6F, .halvings = 2U}, .width = 0.003F, .depth = 0.0022F, .fullness = 1.8F}, .turns = 2U, .seed = 45U};
PRESET material_units material_units_strips = {.size = {0.45F, 0.069F}, .joint = {0.0002F, 0.0002F}, .depth = 0.002F, .cell = material_cell_third, .scatter = {0.3F, 0.0F}, .tolerance = material_tolerance_floor, .edge = material_edge_floor, .turns = 2U, .seed = 46U};
PRESET material_units material_units_chevron = {.size = {0.42F, 0.127F}, .joint = {0.0004F, 0.0004F}, .depth = 0.003F, .angle = 1.5708F, .cell = material_cell_chevron, .tolerance = material_tolerance_floor, .edge = material_edge_floor, .turns = 2U, .seed = 47U};
PRESET material_units material_units_chevron_veneer = {.size = {0.05F, 0.022F}, .depth = 0.0001F, .cell = material_cell_chevron, .tolerance = {.reach = 1.0F, .span = 10.0F}, .edge = material_edge_square, .turns = 2U, .seed = 48U};
PRESET material_units material_units_lamellae = {.size = {0.32F, 0.0125F}, .depth = 0.0002F, .cell = material_cell_running, .scatter = {0.4F, 0.0F}, .tolerance = {.reach = 1.0F, .span = 10.0F}, .edge = material_edge_square, .turns = 2U, .seed = 49U};
PRESET material_units material_units_waney = {.size = {2.4F, 0.115F}, .joint = {0.002F, 0.006F}, .depth = 0.02F, .cell = material_cell_running, .tolerance = {.size = {0.0F, 0.006F}, .tilt = {0.0F, 0.004F}, .thickness = 0.0008F, .wander = 0.005F, .reach = 0.16F, .span = 10.0F}, .edge = {.width = 0.006F, .depth = 0.005F, .fullness = 1.8F}, .turns = 2U, .seed = 50U};
PRESET material_units material_units_fence = {.size = {2.4F, 0.195F}, .joint = {0.004F, 0.03F}, .depth = 0.05F, .angle = 1.5708F, .cell = material_cell_running, .tolerance = {.size = {0.0F, 0.003F}, .tilt = {0.0F, 0.015F}, .turn = 0.002F, .thickness = 0.001F, .wander = 0.0008F, .reach = 0.2F, .span = 10.0F}, .edge = {.breaks = {.share = 0.2F, .size = 0.02F, .slope = 0.3F, .jag = 0.25F, .raggedness = 0.6F, .halvings = 2U}, .width = 0.004F, .depth = 0.003F, .fullness = 1.8F}, .turns = 2U, .seed = 51U};

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto gouged(const material_gouging cuts, const Surface_location at, const uint field) -> Dual<2> {
    constexpr float square_slope = 16.0F / 3.0F;
    const Strand_guide guide = cuts.arc > 0.0F ? swept_guide(at, cuts.angle, cuts.arc) : straight_guide(at, cuts.angle);
    const Dual<2> along = guide.along / cuts.length;
    const Dual<2> across = guide.across / cuts.width;
    const float2 first = metal::floor(float2(along.value, across.value)) - 1.0F;
    const float seen = noise_visibility(metal::length(across.slope));
    const Dual<2> lowest = fold(Steps<9U>(), Dual<2>(INFINITY), [&](const uint index, const Dual<2> held) {
        const float2 cell = first + float2(index % 3U, index / 3U) + 0.5F;
        const float4 draw = cuts.spread * (unit_draws(int4(int2(metal::floor(cell)), 0, 0), field) - 0.5F);
        const Dual<2> u = along - (cell.x + draw.x);
        const Dual<2> v = across - (cell.y + draw.y);
        return min(held, (u * u + v * v) * 4.0F + draw.z);
    });
    return lowest * (cuts.depth * seen) + Dual<2>(0.0F, float2(0.0F), metal::float2x2(0.0F), 0.0F, (1.0F - seen * seen) * square_slope * cuts.depth * cuts.depth * metal::length_squared(across.slope));
}

static inline auto recolored(const Grown wood, const float3 absorbed, const float roughness, const Dual<2> loss) -> Grown {
    const auto surface = with<&metal_surface_properties::base, &metal_surface_properties::roughness>(wood.state.surface, float4(deep_reflectance(absorbed, float3(1.0F)), 1.0F), metal::saturate(roughness));
    return wood.resurfaced(wood.state.with<&Surface_state::surface>(surface).raised(-loss));
}

static inline auto worked(const material_tooling tool, const Grown wood, const Surface_location face) -> Grown {
    const auto scratched = [&] {
        const Strand_sample marks = tool.scratches(straight_guide(face, 0.0F));
        return wood.resurfaced(wood.state.with<&Surface_state::surface>(roughened(wood.state.surface, marks.spread, face)).raised(marks.height));
    };
    const Grown marked = tool.scratches.density > 0.0F ? scratched() : wood;
    const auto held = marked.state.surface;
    return marked.resurfaced(marked.state.with<&Surface_state::surface>(with<&metal_surface_properties::roughness>(held, metal::mix(held.roughness, 1.0F, tool.fuzz))).raised(-(wood.softness() * tool.erosion)));
}

static inline auto charred(const material_charring burn, const Grown wood, const Surface_location face) -> Grown {
    struct Crust {
        Dual<2> open = 0.0F;
        Dual<2> fall = 0.0F;
    };

    const auto cracked = [&]() -> Crust {
        const Fractured crack = fractures(burn.cracks, {face.point.yxz, face.dx.yxz, face.dy.yxz});
        const Dual<2> open = crack.within(crack.opening);
        return {open, exp(-max(crack.edge, 0.0F) / burn.reach) * burn.crown + open * crack.opening};
    };
    const Crust crust = burn.cracks.aperture > 0.0F ? cracked() : Crust{};
    const Dual<2> soft = wood.softness();
    const auto held = wood.state.surface;
    const float burnt = metal::max(metal::saturate(2.0F * burn.degree - 1.0F + soft.value), burn.degree * crust.open.value);
    const float3 scorched = absorption_ratio(held.base.rgb) * (1.0F + burn.degree);
    return recolored(wood, metal::mix(scorched, absorption_ratio(float3(burn.color)), burnt), fourth_mean(held.roughness, burn.roughness, burnt), (soft * burn.depth + crust.fall) * burn.degree);
}

static inline auto greyed(const material_greying weather, const Grown wood, const uint field) -> Grown {
    const Grain_point at = wood.grain;
    const Dual<2> soft = wood.softness();
    const float cloud = weather.unevenness * gradient_noise(branch(field, 1U)).scaled(float3(1.0F / weather.patch_length, 1.0F, 1.0F) / weather.patch)(at.location().point).value / noise_deviation;
    const float reached = metal::saturate(weather.degree * (1.0F + cloud + weather.unevenness * (soft.value - 0.5F)));
    const Opening check = rays_cut(weather.checks, at, branch(field, 2U));
    const float open = metal::saturate(check.share);
    const float mildewed = metal::saturate(weather.mildew_share * (2.0F * soft.value + cloud) + wood.pore.share + open);
    const float3 silver = metal::mix(absorption_ratio(float3(weather.color)), absorption_ratio(float3(weather.mildew)), mildewed);
    const auto held = wood.state.surface;
    return recolored(wood, metal::mix(absorption_ratio(held.base.rgb), silver, metal::max(reached, open)), fourth_mean(held.roughness, weather.roughness, reached), soft * (weather.erosion * reached) + check.depth * weather.opening);
}

static inline auto oiled(const material_oiling oil, const Grown wood) -> Grown {
    const float soaked = oil.uptake * metal::mix(1.0F - wood.solid, 1.0F, wood.pore.share);
    const float skinned = oil.uptake * (1.0F - wood.pore.share);
    const auto held = wood.state.surface;
    const float3 deepened = deep_reflectance(absorption_ratio(held.base.rgb) * (1.0F + oil.deepening * soaked), float3(1.0F)) * metal::powr(float3(oil.tint), 2.0F * soaked);
    const Grown rubbed = recolored(wood, absorption_ratio(metal::mix(deepened, float3(oil.filler), metal::max(wood.pore.share * oil.filling, oil.veil * metal::saturate(wood.softness().value)))), fourth_mean(held.roughness, oil.roughness, skinned), -(wood.pore.depth * oil.filling));
    const auto shown = with<&metal_surface_properties::haze, &metal_surface_properties::haze_spread>(rubbed.state.surface, metal::mix(held.haze, oil.haze, skinned), metal::mix(held.haze_spread, oil.haze_spread, skinned));
    return rubbed.resurfaced(rubbed.state.with<&Surface_state::surface>(shown));
}

inline auto material_timber::operator()(const Surface_state held) const -> Surface_state {
    const bool laid_out = boards.size.x > 0.0F;
    const Laid_unit laid = laid_out ? boards.laid(held) : Laid_unit{held, held.stock.point.xy, float2(INFINITY)};
    const Surface_location face{float3(laid.local, laid.state.stock.point.z), laid.state.stock.dx, laid.state.stock.dy};
    const uint key = laid.state.element;
    const auto cut = [&](const material_gouging marks, const uint lane) { return marks.depth > 0.0F ? gouged(marks, face, branch(key, lane)) : Dual<2>(0.0F); };
    const Dual<2> shape = cut(tooling.blade, 1U) + cut(tooling.feed, 2U);
    const Dual<2> eased = laid_out && laid.state.edge.value < 0.0F ? laid.state.height - held.height : Dual<2>(0.0F);
    const Dual<2> level = shape + eased;
    const bool whole = sawing.match == material_match_continuous;
    const Surface_location stock = whole ? held.stock : face;
    const Surface_location exposed{stock.point + float3(0.0F, 0.0F, level.value), stock.dx + float3(0.0F, 0.0F, level.slope.x), stock.dy + float3(0.0F, 0.0F, level.slope.y)};

    const Surface_state board = laid.state.with<&Surface_state::stock, &Surface_state::element>(exposed, whole ? held.element : key).raised(shape);
    const Grown planed = worked(tooling, wood.grown(sawing(board)), face);
    const Grown burnt = charring.degree > 0.0F ? charred(charring, planed, face) : planed;
    const Grown weathered = metal::max(greying.degree, greying.checks.pitch) > 0.0F ? greyed(greying, burnt, branch(key, 3U)) : burnt;
    const Grown soaked = oiling.uptake > 0.0F ? oiled(oiling, weathered) : weathered;
    const auto rounded = [&] {
        const Dual<2> beyond = soaked.grain.growth - wood.stem.radius;
        const Dual<2> outside = beyond - rind_thickness;
        const Surface_state barked = soaked.state.replaced(dielectric_surface(float3(rind), rind_roughness), coverage(-beyond), material_wood_rind);
        return barked.with<&Surface_state::surface, &Surface_state::edge>(with<&metal_surface_properties::opacity>(barked.surface, barked.surface.opacity * coverage(outside).value), max(barked.edge, outside));
    };
    const Surface_state finished = (rind_thickness > 0.0F ? rounded() : soaked.state).with<&Surface_state::element>(key);
    const auto gathered = [&] { return pointed(finished, profile.bedded(laid.state).with<&Surface_state::surface, &Surface_state::constituent>(with<&metal_surface_properties::opacity>(dielectric_surface(float3(joint), joint_roughness), 1.0F - opening), uint(material_wood_joint))); };
    return laid_out ? gathered() : finished;
}

#endif
