#pragma once

#include "packing.h"
#include "../../shading/parameter.h"

// --- [PRESETS] -------------------------------------------------------------------------

#define MINERAL(red, green, blue, share) {.color = {red, green, blue}, .free_path = {0.0016F, 0.0014F, 0.0012F}, .scattering = share, .roughness = 0.03F, .ior = 1.55F}
#define GLASS(red, green, blue) {.body = {.color = {red, green, blue}, .ior = 1.52F}, .clear = {red, green, blue}, .clarity = 0.8F, .depth = 0.006F, .variety = 0.25F, .stretch = 1.0F}

// --- [MARBLES]

PRESET material_particle_kind material_particle_kind_botticino = {.body = MINERAL(0.56F, 0.50F, 0.41F, 0.4F), .figure = MINERAL(0.45F, 0.35F, 0.255F, 0.3F), .variety = 0.12F, .clouding = 0.3F, .veining = 0.05F, .pitch = 0.013F, .stretch = 2.2F};
PRESET material_particle_kind material_particle_kind_breccia = {.body = MINERAL(0.47F, 0.35F, 0.25F, 0.3F), .figure = MINERAL(0.30F, 0.165F, 0.095F, 0.1F), .variety = 0.2F, .clouding = 0.35F, .veining = 0.08F, .pitch = 0.012F, .stretch = 2.6F};
PRESET material_particle_kind material_particle_kind_bardiglio = {.body = MINERAL(0.37F, 0.35F, 0.31F, 0.3F), .figure = MINERAL(0.13F, 0.115F, 0.105F, 0.1F), .variety = 0.2F, .clouding = 0.2F, .veining = 0.09F, .pitch = 0.01F, .stretch = 4.0F};
PRESET material_particle_kind material_particle_kind_siena = {.body = MINERAL(0.47F, 0.25F, 0.065F, 0.1F), .figure = MINERAL(0.26F, 0.085F, 0.03F, 0.0F), .variety = 0.27F, .clouding = 0.45F, .veining = 0.05F, .pitch = 0.009F, .stretch = 1.8F};
PRESET material_particle_kind material_particle_kind_verona = {.body = MINERAL(0.165F, 0.042F, 0.021F, 0.0F), .figure = MINERAL(0.30F, 0.12F, 0.07F, 0.0F), .variety = 0.36F, .clouding = 0.2F, .veining = 0.03F, .pitch = 0.006F, .stretch = 1.6F};
PRESET material_particle_kind material_particle_kind_alpi = {.body = MINERAL(0.07F, 0.105F, 0.08F, 0.0F), .figure = MINERAL(0.38F, 0.45F, 0.39F, 0.2F), .variety = 0.22F, .clouding = 0.12F, .veining = 0.05F, .pitch = 0.045F, .stretch = 2.4F};
PRESET material_particle_kind material_particle_kind_marquina = {.body = MINERAL(0.022F, 0.022F, 0.024F, 0.0F), .figure = MINERAL(0.52F, 0.50F, 0.49F, 0.2F), .variety = 0.3F, .veining = 0.07F, .pitch = 0.024F, .stretch = 2.4F};

// --- [ROCKS]

PRESET material_particle_kind material_particle_kind_limestone = {.body = MINERAL(0.45F, 0.39F, 0.31F, 0.0F), .figure = MINERAL(0.56F, 0.51F, 0.44F, 0.0F), .variety = 0.16F, .clouding = 0.4F, .veining = 0.05F, .pitch = 0.007F, .stretch = 2.0F};
PRESET material_particle_kind material_particle_kind_sandstone = {.body = MINERAL(0.23F, 0.175F, 0.12F, 0.0F), .figure = MINERAL(0.33F, 0.265F, 0.19F, 0.0F), .variety = 0.3F, .clouding = 0.35F, .veining = 0.03F, .pitch = 0.006F, .stretch = 2.0F};
PRESET material_particle_kind material_particle_kind_basalt = {.body = MINERAL(0.062F, 0.06F, 0.058F, 0.0F), .figure = MINERAL(0.12F, 0.115F, 0.11F, 0.0F), .variety = 0.3F, .clouding = 0.3F, .veining = 0.02F, .pitch = 0.006F, .stretch = 1.6F};
PRESET material_particle_kind material_particle_kind_granite = {.body = MINERAL(0.21F, 0.205F, 0.2F, 0.0F), .figure = MINERAL(0.42F, 0.4F, 0.385F, 0.0F), .variety = 0.25F, .clouding = 0.45F, .veining = 0.02F, .pitch = 0.003F, .stretch = 1.2F};
PRESET material_particle_kind material_particle_kind_ironstone = {.body = MINERAL(0.30F, 0.145F, 0.055F, 0.0F), .figure = MINERAL(0.22F, 0.095F, 0.038F, 0.0F), .variety = 0.27F, .clouding = 0.4F, .veining = 0.03F, .pitch = 0.006F, .stretch = 1.7F};
PRESET material_particle_kind material_particle_kind_quartz = {.body = MINERAL(0.56F, 0.53F, 0.47F, 0.3F), .figure = MINERAL(0.41F, 0.38F, 0.33F, 0.2F), .variety = 0.2F, .clouding = 0.3F, .veining = 0.03F, .pitch = 0.004F, .stretch = 1.5F};

// --- [GLASSES]

PRESET material_particle_kind material_particle_kind_clear_glass = GLASS(0.86F, 0.94F, 0.91F);
PRESET material_particle_kind material_particle_kind_sea_glass = GLASS(0.30F, 0.60F, 0.53F);
PRESET material_particle_kind material_particle_kind_cobalt_glass = GLASS(0.05F, 0.18F, 0.48F);
PRESET material_particle_kind material_particle_kind_amber_glass = GLASS(0.58F, 0.24F, 0.045F);
PRESET material_particle_kind material_particle_kind_mother_of_pearl = {.body = MINERAL(0.70F, 0.67F, 0.62F, 0.4F), .figure = MINERAL(0.55F, 0.52F, 0.50F, 0.3F), .variety = 0.1F, .clouding = 0.35F, .veining = 0.04F, .pitch = 0.003F, .stretch = 6.0F, .nacre = 0.42F};

// --- [MIXES]

#define SAND_KINDS .parts = {{.kind = material_particle_kind_sandstone, .share = 0.42F, .fining = 0.1F}, {.kind = material_particle_kind_basalt, .share = 0.2F}, {.kind = material_particle_kind_quartz, .share = 0.18F, .fining = 0.1F}, {.kind = material_particle_kind_ironstone, .share = 0.12F, .fining = -0.3F}, {.kind = material_particle_kind_granite, .share = 0.08F, .fining = -0.1F}}

PRESET material_aggregate material_aggregate_sand = {.packing = {.grading = material_grading_sand, .shape = material_particle_shape_weathered, .volume = 0.42F, .film = 0.00005F, .seed = 17U}, SAND_KINDS};
PRESET material_aggregate material_aggregate_concrete = {.packing = {.grading = material_grading_concrete, .shape = material_particle_shape_weathered, .volume = 0.55F, .film = 0.0001F, .patch = 0.3F, .segregation = 0.2F, .seed = 16U}, SAND_KINDS};

#undef MINERAL
#undef GLASS
#undef SAND_KINDS
