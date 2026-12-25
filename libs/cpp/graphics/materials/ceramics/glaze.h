#pragma once

#include "../../shading/substances.h"
#include "../aggregates/matrix.h"
#include "../coatings/films.h"
#include "brick.h"
#include "../layouts/joints.h"
#include "../layouts/units.h"
#include "../stage.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.15F) material_glaze {
    material_coating melt;
    material_spots spots MEANING("Crystals that gathered where bubbles broke");
    material_spots pinholes MEANING("Bubbles that broke as the melt set");
    STAGE

#ifdef __METAL_VERSION__
    template <typename Body>
    auto over(const Surface_state held, const Body body) const -> Surface_state;
#endif
} material_glaze;

typedef struct ROLE(substance, 0.6F) material_glazed_tile {
    material_matrix clay;
    material_forming forming;
    material_glaze glaze;
    material_units units;
    material_joint joint;
    material_matrix grout;
    STAGE
} material_glazed_tile;

enum { material_glazed_tile_clay = 0U, material_glazed_tile_glaze = 1U, material_glazed_tile_grout = 2U };

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Body>
inline auto material_glaze::over(const Surface_state held, const Body body) const -> Surface_state {
    return melt.over(held, body) >> spots >> pinholes;
}

inline auto material_glaze::operator()(const Surface_state held) const -> Surface_state { return held >> melt >> spots >> pinholes; }

inline auto material_glazed_tile::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state unit = units(held);
    const Surface_state piece = unit.with<&Surface_state::site, &Surface_state::constituent>(unit.stock, uint(material_glazed_tile_clay));
    const Surface_state fired = glaze.over(piece, [&](const Surface_state at) { return at >> clay >> forming; }).with<&Surface_state::site>(held.site);
    return pointed(fired, joint.bedded(unit).with<&Surface_state::constituent>(uint(material_glazed_tile_grout)) >> grout);
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

// --- [BODIES]

PRESET material_matrix material_clay_porcelain = {.color = {0.78F, 0.76F, 0.71F}, .porosity = 0.01F, .relief = 0.00006F, .pitch = 0.02F, .persistence = 0.5F, .mottle = 0.01F, .patch = 0.05F, .marbling = 0.75F, .roughness = 0.6F, .seed = 1U};
PRESET material_matrix material_clay_stoneware = {.color = {0.4F, 0.29F, 0.185F}, .porosity = 0.04F,
    .sand = {.color = {0.55F, 0.45F, 0.33F}, .dark = {0.2F, 0.12F, 0.07F}, .opacity = 0.35F, .size = 0.0007F, .share = 0.12F, .relief = 0.15F, .raggedness = 0.15F, .roughness = 0.7F, .halvings = 1U, .seed = 3U},
    .grit = {.color = {0.12F, 0.05F, 0.025F}, .dark = {0.03F, 0.014F, 0.008F}, .opacity = 0.9F, .size = 0.0014F, .share = 0.008F, .relief = 0.05F, .raggedness = 0.25F, .roughness = 0.6F, .halvings = 2U, .seed = 14U},
    .relief = 0.0002F, .pitch = 0.02F, .persistence = 0.55F, .mottle = 0.06F, .patch = 0.04F, .marbling = 0.75F, .roughness = 0.75F, .seed = 1U};
PRESET material_matrix material_grout_pale = {.color = {0.5F, 0.47F, 0.42F}, .porosity = 0.3F,
    .sand = {.color = {0.62F, 0.58F, 0.5F}, .dark = {0.3F, 0.27F, 0.23F}, .opacity = 0.6F, .size = 0.0005F, .share = 0.4F, .relief = 0.3F, .raggedness = 0.2F, .roughness = 0.85F, .halvings = 1U, .seed = 13U},
    .relief = 0.0002F, .pitch = 0.01F, .persistence = 0.6F, .mottle = 0.08F, .patch = 0.04F, .marbling = 0.75F, .roughness = 0.9F, .seed = 4U};

PRESET material_forming material_forming_pressed_tile = {.swell = 0.00005F, .reach = 0.06F, .seed = 2U};
PRESET material_forming material_forming_chiseled = {.pores = {.size = 0.003F, .share = 0.012F, .relief = -0.5F, .raggedness = 0.25F, .halvings = 2U, .seed = 5U}, .swell = 0.0007F, .reach = 0.035F, .seed = 2U};

// --- [LAYOUTS]

PRESET material_units material_units_wall_tile = {.size = {0.123F, 0.123F}, .joint = {0.002F, 0.002F}, .depth = 0.004F, .cell = material_cell_stack, .cut = {1.0F, 1.0F, 1.0F}, .tolerance = {.shift = {0.0002F, 0.0002F}, .size = {0.0002F, 0.0002F}, .tilt = {0.0015F, 0.0015F}, .turn = 0.0008F, .thickness = 0.0002F}, .edge = {.width = 0.0014F, .depth = 0.0008F, .fullness = 2.0F, .corner = 0.0006F}, .turns = 4U, .seed = 5U};
PRESET material_units material_units_finger_tile = {.size = {0.0803F, 0.3541F}, .joint = {0.003F, 0.003F}, .depth = 0.004F, .cell = material_cell_stack, .cut = {1.0F, 1.0F, 1.0F}, .tolerance = {.shift = {0.0003F, 0.0003F}, .size = {0.0003F, 0.0003F}, .tilt = {0.004F, 0.0015F}, .turn = 0.001F, .thickness = 0.0004F, .wander = 0.0001F, .reach = 0.05F}, .edge = {.width = 0.002F, .depth = 0.001F, .fullness = 2.0F, .corner = 0.001F}, .turns = 2U, .seed = 6U};
PRESET material_units material_units_zellige = {.size = {0.0996F, 0.0996F}, .joint = {0.0014F, 0.0014F}, .depth = 0.004F, .cell = material_cell_stack, .cut = {1.0F, 1.0F, 1.0F}, .tolerance = {.shift = {0.0004F, 0.0004F}, .size = {0.0006F, 0.0006F}, .tilt = {0.012F, 0.012F}, .turn = 0.005F, .thickness = 0.0008F, .wander = 0.0004F, .reach = 0.03F}, .edge = {.breaks = {.share = 0.2F, .size = 0.01F, .slope = 0.25F, .jag = 0.4F, .raggedness = 0.6F, .halvings = 3U}, .width = 0.0012F, .depth = 0.0006F, .fullness = 1.4F, .corner = 0.0008F}, .turns = 4U, .seed = 7U};
PRESET material_units material_units_fishscale_tile = {.size = {0.076F, 0.1765F}, .joint = {0.002F, 0.002F}, .depth = 0.004F, .cell = material_cell_fishscale, .tolerance = {.shift = {0.0003F, 0.0003F}, .tilt = {0.004F, 0.004F}, .turn = 0.002F, .thickness = 0.0002F, .wander = 0.00012F, .reach = 0.03F, .raggedness = 0.5F}, .edge = {.width = 0.0025F, .depth = 0.0014F, .fullness = 2.0F, .corner = 0.0008F}, .cut = {1.0F, 1.0F, 1.0F}, .seed = 61U};
PRESET material_units material_units_penny_tile = {.size = {0.0485F, 0.0485F}, .joint = {0.002F, 0.002F}, .depth = 0.004F, .cell = material_cell_penny, .tolerance = {.shift = {0.0003F, 0.0003F}, .tilt = {0.004F, 0.004F}, .turn = 0.002F, .thickness = 0.0002F, .wander = 0.00012F, .reach = 0.03F, .raggedness = 0.5F}, .edge = {.width = 0.0025F, .depth = 0.0014F, .fullness = 2.0F, .corner = 0.0008F}, .cut = {1.0F, 1.0F, 1.0F}, .seed = 62U};
PRESET material_units material_units_roundel_tile = {.size = {0.3095F, 0.3095F}, .joint = {0.002F, 0.002F}, .depth = 0.004F, .cell = material_cell_roundel, .tolerance = {.shift = {0.0003F, 0.0003F}, .tilt = {0.004F, 0.004F}, .turn = 0.002F, .thickness = 0.0002F, .wander = 0.00012F, .reach = 0.03F, .raggedness = 0.5F}, .edge = {.width = 0.0025F, .depth = 0.0014F, .fullness = 2.0F, .corner = 0.0008F}, .cut = {1.0F, 1.0F, 1.0F}, .seed = 63U};

PRESET material_joint material_joint_wall_tile = {.recess = 0.0012F, .hollow = 0.0003F, .fullness = 2.0F, .feather = 2.0F};
PRESET material_joint material_joint_finger_tile = {.recess = 0.0012F, .hollow = 0.0004F, .fullness = 2.0F, .feather = 2.0F};
PRESET material_joint material_joint_zellige = {.recess = 0.0008F, .fullness = 2.0F, .feather = 1.0F};

// --- [SPOTS]

PRESET material_spots material_spots_oil = {.color = {0.36F, 0.33F, 0.3F}, .metalness = 0.55F, .dark = {0.36F, 0.33F, 0.3F}, .opacity = 0.85F, .size = 0.0055F, .share = 0.63F, .relief = -0.015F, .raggedness = 0.12F, .grading = 0.25F, .depth = 0.0009F, .roughness = 0.28F, .halvings = 3U, .seed = 47U};
PRESET material_spots material_spots_hare_fur = {.color = {0.3F, 0.13F, 0.045F}, .metalness = 0.15F, .dark = {0.3F, 0.13F, 0.045F}, .opacity = 0.7F, .size = 0.0018F, .share = 0.51F, .relief = -0.011F, .raggedness = 0.12F, .grading = 0.25F, .running = 17.0F, .fall = 1.5708F, .depth = 0.0006F, .roughness = 0.3F, .halvings = 2U, .seed = 49U};
PRESET material_spots material_spots_pinholes = {.color = {0.24F, 0.1F, 0.06F}, .dark = {0.24F, 0.1F, 0.06F}, .opacity = 0.8F, .size = 0.0016F, .share = 0.0041F, .relief = -0.25F, .raggedness = 0.12F, .grading = 0.25F, .roughness = 0.6F, .halvings = 2U, .seed = 55U};

// --- [GLAZES]

PRESET material_glaze material_glaze_clear = {
    .melt = {.film = {.thickness = 0.0003F, .leveling = 0.006F, .cling = 0.35F, .unevenness = 0.08F, .reach = 0.03F, .batch = 0.06F, .drainage = 0.002F, .gathering = 0.15F, .roughness = 0.05F, .ior = 1.52F}, .seed = 41U}};
PRESET material_glaze material_glaze_celadon = {
    .melt = {.film = {.colorants = {{{{0.21F, 0.36F, 0.27F}, 900.0F}, 1.0F}}, .thickness = 0.0008F, .leveling = 0.012F, .cling = 0.2F, .unevenness = 0.16F, .reach = 0.05F, .batch = 0.18F, .drainage = 0.0045F, .gathering = 0.35F, .roughness = 0.07F, .ior = 1.52F}, .seed = 43U}};
PRESET material_glaze material_glaze_turquoise = {
    .melt = {.film = {.colorants = {{pigment_titanium_white, 0.04F}, {pigment_cobalt_turquoise, 0.0157F}, {pigment_ivory_black, 0.0287F}}, .thickness = 0.00006F, .leveling = 0.006F, .cling = 0.4F, .unevenness = 0.25F, .reach = 0.09F, .batch = 0.12F, .drainage = 0.003F, .gathering = 0.3F, .roughness = 0.12F, .ior = 1.52F}, .seed = 45U}};
PRESET material_glaze material_glaze_tenmoku_oil_spot = {
    .melt = {.film = {.colorants = {{{{0.022F, 0.0065F, 0.004F}, 1500.0F}, 1.0F}}, .thickness = 0.0011F, .leveling = 0.012F, .cling = 0.12F, .unevenness = 0.15F, .reach = 0.04F, .batch = 0.1F, .drainage = 0.005F, .gathering = 0.3F, .roughness = 0.08F, .ior = 1.56F}, .seed = 46U},
    .spots = material_spots_oil};
PRESET material_glaze material_glaze_hare_fur = {
    .melt = {.film = {.colorants = {{{{0.03F, 0.009F, 0.005F}, 1500.0F}, 1.0F}}, .thickness = 0.001F, .leveling = 0.012F, .cling = 0.12F, .unevenness = 0.2F, .reach = 0.05F, .batch = 0.1F, .drainage = 0.006F, .gathering = 0.4F, .roughness = 0.1F, .ior = 1.56F}, .seed = 48U},
    .spots = material_spots_hare_fur};
PRESET material_glaze material_glaze_crackle = {
    .melt = {.film = {.colorants = {{{{0.6F, 0.62F, 0.52F}, 1500.0F}, 1.0F}}, .thickness = 0.0009F, .leveling = 0.012F, .cling = 0.3F, .unevenness = 0.1F, .reach = 0.05F, .batch = 0.08F, .drainage = 0.003F, .gathering = 0.25F, .roughness = 0.09F, .ior = 1.52F},
        .cracks = {.filling = {.body = {.color = {0.035F, 0.022F, 0.013F}, .roughness = 0.6F, .ior = 1.5F}, .alteration = {0.62F, 0.5F, 0.36F}, .alteration_strength = 0.7F, .opacity = 1.0F, .alteration_reach = 0.0012F, .alteration_spread = 0.6F},
            .walls = {.amplitude = 0.0016F, .reach = 0.03F, .hurst = 0.75F, .ductility = 0.6F}, .across = 0.09F, .along = 0.09F, .turn = 1.3F, .spread = 0.6F, .bend = 0.7F, .share = 1.0F,
            .aperture = 0.00042F, .aperture_spread = 0.35F, .scaling = 0.9F, .zone = 0.06F, .zoning = 0.4F, .divisions = 9U, .division = 0.93F, .seed = 50U},
        .loss = {.cut = 0.0007F},
        .seed = 51U}};
PRESET material_glaze material_glaze_crawled = {
    .melt = {.film = {.colorants = {{pigment_titanium_white, 0.02F}}, .thickness = 0.0009F, .leveling = 0.01F, .cling = 0.5F, .unevenness = 0.1F, .reach = 0.03F, .drainage = 0.002F, .roughness = 0.38F, .ior = 1.5F},
        .loss = {.fronts = {.preference = {.seam = 0.6F, .reach = 0.01F, .clustering = 0.5F, .cluster = 0.05F}, .sites = {.spacing = 0.009F, .delay = 1.5F, .speed = 0.0016F, .speed_spread = 1.0F, .raggedness = 0.25F}, .grain = 0.008F, .seed = 52U}, .dose = 2.2F, .rolling = 0.0012F},
        .seed = 53U}};
PRESET material_glaze material_glaze_zellige = {
    .melt = {.film = {.colorants = {{pigment_titanium_white, 0.01F}, {pigment_viridian, 0.6F}, {pigment_cobalt_turquoise, 0.02F}}, .thickness = 0.00016F, .leveling = 0.008F, .cling = 0.2F, .unevenness = 0.45F, .reach = 0.045F, .batch = 0.4F, .drainage = 0.0025F, .gathering = 0.4F, .roughness = 0.07F, .ior = 1.54F},
        .loss = {.chipping = 1.0F},
        .seed = 54U},
    .pinholes = material_spots_pinholes};

// --- [TILES]

PRESET material_glazed_tile material_glazed_tile_clear = {.clay = material_clay_porcelain, .forming = material_forming_pressed_tile, .glaze = material_glaze_clear, .units = material_units_wall_tile, .joint = material_joint_wall_tile, .grout = material_grout_pale};
PRESET material_glazed_tile material_glazed_tile_celadon = {.clay = material_clay_porcelain, .forming = material_forming_pressed_tile, .glaze = material_glaze_celadon, .units = material_units_wall_tile, .joint = material_joint_wall_tile, .grout = material_grout_pale};
PRESET material_glazed_tile material_glazed_tile_turquoise = {.clay = material_clay_stoneware, .forming = material_forming_pressed_tile, .glaze = material_glaze_turquoise, .units = material_units_finger_tile, .joint = material_joint_finger_tile, .grout = material_grout_pale};
PRESET material_glazed_tile material_glazed_tile_tenmoku = {.clay = material_clay_stoneware, .forming = material_forming_pressed_tile, .glaze = material_glaze_tenmoku_oil_spot, .units = material_units_wall_tile, .joint = material_joint_wall_tile, .grout = material_grout_pale};
PRESET material_glazed_tile material_glazed_tile_hare_fur = {.clay = material_clay_stoneware, .forming = material_forming_pressed_tile, .glaze = material_glaze_hare_fur, .units = material_units_wall_tile, .joint = material_joint_wall_tile, .grout = material_grout_pale};
PRESET material_glazed_tile material_glazed_tile_crackle = {.clay = material_clay_porcelain, .forming = material_forming_pressed_tile, .glaze = material_glaze_crackle, .units = material_units_wall_tile, .joint = material_joint_wall_tile, .grout = material_grout_pale};
PRESET material_glazed_tile material_glazed_tile_crawled = {.clay = material_clay_stoneware, .forming = material_forming_pressed_tile, .glaze = material_glaze_crawled, .units = material_units_wall_tile, .joint = material_joint_wall_tile, .grout = material_grout_pale};
PRESET material_glazed_tile material_glazed_tile_zellige = {.clay = material_clay_terracotta, .forming = material_forming_chiseled, .glaze = material_glaze_zellige, .units = material_units_zellige, .joint = material_joint_zellige, .grout = material_grout_pale};
PRESET material_glazed_tile material_glazed_tile_fishscale = {.clay = material_clay_porcelain, .forming = material_forming_pressed_tile, .glaze = material_glaze_clear, .units = material_units_fishscale_tile, .joint = material_joint_wall_tile, .grout = material_grout_pale};
PRESET material_glazed_tile material_glazed_tile_penny = {.clay = material_clay_porcelain, .forming = material_forming_pressed_tile, .glaze = material_glaze_celadon, .units = material_units_penny_tile, .joint = material_joint_wall_tile, .grout = material_grout_pale};
PRESET material_glazed_tile material_glazed_tile_roundel = {.clay = material_clay_porcelain, .forming = material_forming_pressed_tile, .glaze = material_glaze_clear, .units = material_units_roundel_tile, .joint = material_joint_wall_tile, .grout = material_clay_terracotta};
