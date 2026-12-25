#pragma once

#include "surfaces.h"

// --- [VALUES] --------------------------------------------------------------------------

// --- [RING_POROUS]

PRESET material_log_anatomy material_log_anatomy_oak MEANING("Quercus robur, petraea, alba. Vessels, rays: Richter and Dallwitz fagqu-wh. Years: Wood Research 57(4) 2012. Density: hal-02630990. Color: Maderas 19(2) 2017") = {
    .heartwood = {0.657F, 0.407F, 0.255F, 0.61F}, .sapwood = {0.74F, 0.55F, 0.37F, 0.79F}, .extractive = {0.42F, 0.24F, 0.13F, 0.08F}, .rays = {{0.001F, 0.012F, 0.0002F}, {0.00012F, 0.0004F, 0.000015F}},
    .ring = 0.0021F, .latewood = 0.61F, .onset = 0.2F, .living = 0.03F, .vessel = {0.00029F, 0.00004F}, .crowding = {7.0F, 40.0F}, .rows = 2.0F};
PRESET material_log_anatomy material_log_anatomy_ash MEANING("Fraxinus excelsior. Vessels: Annals of Forest Science 67 2010. Rays: Richter and Dallwitz olefr-as. Density: The Wood Database") = {
    .heartwood = {0.70F, 0.53F, 0.37F, 0.60F}, .sapwood = {0.74F, 0.58F, 0.42F, 0.74F}, .rays = {{}, {0.00014F, 0.0004F, 0.00003F}},
    .ring = 0.003F, .latewood = 0.65F, .onset = 0.2F, .living = 0.12F, .vessel = {0.00029F, 0.00005F}, .crowding = {9.0F, 25.0F}, .rows = 2.5F};
PRESET material_log_anatomy material_log_anatomy_teak MEANING("Tectona grandis. Vessels, rays: Richter and Dallwitz vertegra. Color: hal-00883553. Density: The Wood Database") = {
    .heartwood = {0.411F, 0.231F, 0.114F, 0.60F}, .sapwood = {0.632F, 0.436F, 0.244F, 0.70F}, .extractive = {0.10F, 0.046F, 0.02F, 0.10F}, .deposit = {0.55F, 0.40F, 0.18F, 0.25F}, .rays = {{}, {0.00017F, 0.0005F, 0.00004F}},
    .ring = 0.0032F, .latewood = 0.6F, .onset = 0.4F, .living = 0.03F, .vessel = {0.0002F, 0.000075F}, .crowding = {8.0F, 6.0F}, .rows = 1.5F};

// --- [DIFFUSE_POROUS]

PRESET material_log_anatomy material_log_anatomy_walnut MEANING("Juglans nigra. Vessels, rays: Richter and Dallwitz jugjureg. Years: PMC10926496. Color: Bremaud thesis 2006. Density: The Wood Database") = {
    .heartwood = {0.252F, 0.163F, 0.120F, 0.57F}, .sapwood = {0.60F, 0.47F, 0.33F, 0.65F}, .extractive = {0.095F, 0.056F, 0.040F, 0.18F}, .rays = {{}, {0.00014F, 0.0004F, 0.00005F}},
    .ring = 0.0025F, .latewood = 0.4F, .onset = 0.7F, .living = 0.04F, .vessel = {0.0002F, 0.0001F}, .crowding = {8.0F, 6.0F}, .rows = 4.0F};
PRESET material_log_anatomy material_log_anatomy_maple MEANING("Acer saccharum, color of A. pseudoplatanus. Vessels, rays: Richter and Dallwitz aceac-ma. Color: Maderas 19(2) 2017. Density: The Wood Database") = {
    .heartwood = {0.60F, 0.42F, 0.29F, 0.69F}, .sapwood = {0.691F, 0.521F, 0.374F, 0.82F}, .rays = {{0.0004F, 0.0009F, 0.00009F}, {0.00015F, 0.0003F, 0.00002F}},
    .ring = 0.0024F, .latewood = 0.1F, .onset = 0.15F, .living = 0.2F, .vessel = {0.000065F, 0.00005F}, .crowding = {38.0F, 38.0F}};
PRESET material_log_anatomy material_log_anatomy_cherry MEANING("Prunus serotina, color of P. avium. Vessels, rays: Richter and Dallwitz rospravi. Color: Bremaud thesis 2006. Density: The Wood Database") = {
    .heartwood = {0.536F, 0.297F, 0.151F, 0.54F}, .sapwood = {0.69F, 0.50F, 0.33F, 0.68F}, .extractive = {0.25F, 0.09F, 0.035F, 0.05F}, .deposit = {0.30F, 0.12F, 0.045F, 0.4F}, .rays = {{0.0005F, 0.0008F, 0.00006F}, {0.00013F, 0.0003F, 0.00002F}},
    .ring = 0.0024F, .latewood = 0.2F, .onset = 0.5F, .living = 0.03F, .vessel = {0.00005F, 0.00003F}, .crowding = {90.0F, 70.0F}, .rows = 6.0F};
PRESET material_log_anatomy material_log_anatomy_birch MEANING("Betula pendula, alleghaniensis. Vessels, rays: Richter and Dallwitz betbe-bi. Years: PMC6940356. Color: Acta Facultatis Xylologiae 65(1) 2023") = {
    .heartwood = {0.70F, 0.47F, 0.31F, 0.62F}, .sapwood = {0.781F, 0.550F, 0.374F, 0.74F}, .rays = {{}, {0.00006F, 0.0003F, 0.00003F}},
    .ring = 0.0026F, .latewood = 0.12F, .onset = 0.4F, .living = 0.2F, .vessel = {0.00009F, 0.00007F}, .crowding = {50.0F, 50.0F}};
PRESET material_log_anatomy material_log_anatomy_beech MEANING("Fagus sylvatica. Vessels, rays: Richter and Dallwitz fagfasyl. Years: PMC9024210. Color: Forests 14(6) 1103 2023. Density: The Wood Database") = {
    .heartwood = {0.733F, 0.512F, 0.355F, 0.68F}, .sapwood = {0.818F, 0.570F, 0.401F, 0.84F}, .rays = {{0.0007F, 0.002F, 0.00016F}, {0.0003F, 0.0004F, 0.00003F}},
    .ring = 0.0018F, .latewood = 0.2F, .onset = 0.5F, .living = 0.15F, .vessel = {0.00006F, 0.00004F}, .crowding = {125.0F, 100.0F}};
PRESET material_log_anatomy material_log_anatomy_mahogany MEANING("Swietenia macrophylla. Vessels, rays: Richter and Dallwitz melswmac. Color: Bremaud thesis 2006. Interlock: hal-01850456 for its span") = {
    .heartwood = {0.414F, 0.183F, 0.086F, 0.57F}, .sapwood = {0.62F, 0.45F, 0.30F, 0.65F}, .extractive = {0.19F, 0.065F, 0.028F, 0.08F}, .deposit = {0.12F, 0.03F, 0.014F, 0.3F}, .rays = {{}, {0.00014F, 0.0005F, 0.00004F}},
    .ring = 0.004F, .latewood = 0.3F, .onset = 0.9F, .living = 0.04F, .vessel = {0.00016F, 0.00015F}, .crowding = {8.0F, 8.0F}, .interlock = 0.1F, .interlock_span = 0.05F};
PRESET material_log_anatomy material_log_anatomy_sapele MEANING("Entandrophragma cylindricum. Vessels, rays: Richter and Dallwitz melencyl. Color: Forests 10(4) 322 2019. Years: PMC4373839. Interlock: hal-01850456 for its span") = {
    .heartwood = {0.350F, 0.179F, 0.117F, 0.64F}, .sapwood = {0.60F, 0.44F, 0.31F, 0.72F}, .extractive = {0.17F, 0.066F, 0.040F, 0.08F}, .deposit = {0.11F, 0.032F, 0.018F, 0.4F}, .rays = {{}, {0.00017F, 0.0004F, 0.00005F}},
    .ring = 0.0019F, .latewood = 0.3F, .onset = 0.9F, .living = 0.05F, .vessel = {0.00014F, 0.00013F}, .crowding = {13.0F, 13.0F}, .interlock = 0.3F, .interlock_span = 0.035F};
PRESET material_log_anatomy material_log_anatomy_wenge MEANING("Millettia laurentii, its years being bands of pale parenchyma. Vessels, rays: Richter and Dallwitz papmilau. Color: Forests 10(4) 322 2019") = {
    .heartwood = {0.27F, 0.17F, 0.115F, 0.80F}, .sapwood = {0.60F, 0.48F, 0.34F, 0.92F}, .extractive = {0.060F, 0.034F, 0.024F, 0.62F}, .deposit = {0.05F, 0.028F, 0.018F, 0.4F}, .rays = {{}, {0.00014F, 0.0004F, 0.00004F}},
    .ring = 0.0008F, .latewood = 0.62F, .onset = 0.12F, .affinity = 1.0F, .living = 0.03F, .vessel = {0.00026F, 0.00025F}, .crowding = {2.0F, 2.0F}, .interlock = 0.05F, .interlock_span = 0.05F};
PRESET material_log_anatomy material_log_anatomy_ebony MEANING("Diospyros crassiflora. Vessels, rays: Richter and Dallwitz ebedi-bl. Color: Bremaud thesis 2006. Density: The Wood Database") = {
    .heartwood = {0.057F, 0.049F, 0.046F, 0.95F}, .sapwood = {0.55F, 0.40F, 0.28F, 1.0F}, .extractive = {0.17F, 0.095F, 0.06F, 0.05F}, .deposit = {0.012F, 0.010F, 0.009F, 0.7F}, .rays = {{}, {0.00006F, 0.0004F, 0.000012F}},
    .ring = 0.003F, .latewood = 0.5F, .onset = 0.9F, .living = 0.05F, .vessel = {0.000125F, 0.0001F}, .crowding = {8.0F, 8.0F}, .interlock = 0.05F, .interlock_span = 0.04F};
PRESET material_log_anatomy material_log_anatomy_rosewood MEANING("Dalbergia nigra. Vessels, rays: Richter and Dallwitz papdanig. Color: Bremaud thesis 2006. Density: Wood Handbook GTR-190") = {
    .heartwood = {0.27F, 0.10F, 0.050F, 0.80F}, .sapwood = {0.62F, 0.47F, 0.31F, 0.90F}, .extractive = {0.030F, 0.012F, 0.0085F, 0.22F}, .deposit = {0.045F, 0.016F, 0.010F, 0.4F}, .rays = {{}, {0.0001F, 0.0003F, 0.00003F}},
    .ring = 0.0032F, .latewood = 0.3F, .onset = 0.4F, .affinity = 0.85F, .living = 0.03F, .vessel = {0.000175F, 0.00016F}, .crowding = {2.0F, 2.0F}};
PRESET material_log_anatomy material_log_anatomy_zebrawood MEANING("Microberlinia brazzavillensis. Vessels, rays: Richter and Dallwitz caemibra. Color: Forests 10(4) 322 2019, dark zones apart. Interlock: hal-01850456 for its span") = {
    .heartwood = {0.50F, 0.33F, 0.20F, 0.72F}, .sapwood = {0.66F, 0.53F, 0.37F, 0.80F}, .extractive = {0.10F, 0.048F, 0.028F, 0.26F}, .deposit = {0.14F, 0.07F, 0.035F, 0.3F}, .rays = {{}, {0.00008F, 0.0003F, 0.000015F}},
    .ring = 0.0028F, .latewood = 0.4F, .onset = 0.6F, .living = 0.06F, .vessel = {0.000205F, 0.0002F}, .crowding = {7.0F, 7.0F}, .interlock = 0.1F, .interlock_span = 0.05F};

// --- [SOFTWOOD]

PRESET material_log_anatomy material_log_anatomy_pine MEANING("Pinus sylvestris. Years, density, spiral: PMC4267932. Canals: IAWA softwood list, SGGW 94 2016. Color: Maderas 19(2) 2017") = {
    .heartwood = {0.752F, 0.564F, 0.338F, 0.328F}, .sapwood = {0.80F, 0.64F, 0.44F, 0.754F}, .deposit = {0.60F, 0.34F, 0.12F, 0.8F}, .rays = {{}, {0.0002F, 0.0002F, 0.000012F}},
    .ring = 0.0033F, .latewood = 0.17F, .onset = 0.3F, .living = 0.06F, .vessel = {0.000135F, 0.000135F}, .crowding = {0.69F, 0.69F}, .spiral = 0.014F};
PRESET material_log_anatomy material_log_anatomy_spruce MEANING("Picea abies. Years: PMC9024210. Density: arXiv 1509.04012. Spiral: Sall 2002. Canals: SGGW 94 2016. Color: Maderas 19(2) 2017") = {
    .heartwood = {0.800F, 0.620F, 0.420F, 0.33F}, .sapwood = {0.81F, 0.64F, 0.45F, 0.741F}, .deposit = {0.60F, 0.38F, 0.16F, 0.8F}, .rays = {{}, {0.0002F, 0.00025F, 0.000012F}},
    .ring = 0.0025F, .latewood = 0.15F, .onset = 0.4F, .living = 0.05F, .vessel = {0.00007F, 0.00007F}, .crowding = {0.2F, 0.2F}, .spiral = 0.055F};
PRESET material_log_anatomy material_log_anatomy_larch MEANING("Larix decidua. Years: Forest and Landscape Working Papers 23 2007. Density: PMC10168074. Canals: SGGW 94 2016. Color: Maderas 19(2) 2017") = {
    .heartwood = {0.635F, 0.389F, 0.248F, 0.36F}, .sapwood = {0.75F, 0.57F, 0.38F, 0.75F}, .deposit = {0.45F, 0.20F, 0.07F, 0.8F}, .rays = {{}, {0.0002F, 0.00025F, 0.000012F}},
    .ring = 0.0025F, .latewood = 0.35F, .onset = 0.1F, .living = 0.02F, .vessel = {0.00007F, 0.00007F}, .crowding = {0.16F, 0.16F}, .spiral = 0.05F};
PRESET material_log_anatomy material_log_anatomy_cedar MEANING("Thuja plicata. Density: Properties of western red cedar, Forintek. Color: Bremaud thesis 2006. Rays: InsideWood") = {
    .heartwood = {0.377F, 0.196F, 0.105F, 0.285F}, .sapwood = {0.74F, 0.61F, 0.45F, 0.60F}, .extractive = {0.20F, 0.085F, 0.045F, 0.12F}, .rays = {{}, {0.0002F, 0.0002F, 0.000012F}},
    .ring = 0.0015F, .latewood = 0.15F, .onset = 0.15F, .living = 0.025F};

// --- [YEARS]

PRESET material_sequence material_years_even = {.contrast = {0.35F, 1.0F, 0.2F, 0.0F}, .coherence = {0.2F, 0.35F, 0.3F, 0.0F}, .thickness = 1.0F, .variation = 0.55F, .correlation = 0.35F, .extent = 40.0F, .pinching = 0.5F, .doublings = 5U};
PRESET material_sequence material_years_uneven = {.contrast = {0.35F, 1.6F, 0.2F, 0.0F}, .coherence = {0.2F, 0.2F, 0.3F, 0.0F}, .thickness = 1.0F, .variation = 0.7F, .correlation = 0.35F, .extent = 40.0F, .pinching = 0.6F, .doublings = 5U};
PRESET material_sequence material_years_northern = {.contrast = {0.45F, 1.0F, 0.35F, 0.0F}, .coherence = {0.3F, 0.35F, 0.3F, 0.0F}, .thickness = 1.0F, .variation = 0.55F, .correlation = 0.45F, .extent = 60.0F, .pinching = 0.3F, .doublings = 5U};

// --- [STEMS]

PRESET material_stem material_stem_broadleaf = {.years = material_years_even,
    .swells = {.amplitude = 0.004F, .wavelength = 0.09F, .hinge = 0.28F, .persistence = 0.09F, .roughness = 0.45F, .octaves = 4U}, .radius = 0.3F, .taper = 0.01F, .eccentricity = 0.12F, .sweep = 0.012F, .sweep_span = 0.9F};
PRESET material_stem material_stem_tropical = {.years = material_years_uneven,
    .swells = {.amplitude = 0.005F, .wavelength = 0.11F, .hinge = 0.3F, .persistence = 0.11F, .roughness = 0.48F, .octaves = 4U}, .radius = 0.4F, .taper = 0.007F, .eccentricity = 0.08F, .sweep = 0.012F, .sweep_span = 1.1F};
PRESET material_stem material_stem_conifer = {.years = material_years_northern,
    .swells = {.amplitude = 0.0025F, .wavelength = 0.08F, .hinge = 0.35F, .persistence = 0.08F, .roughness = 0.42F, .octaves = 4U},
    .branches = {.color = {0.24F, 0.095F, 0.035F, 0.7F}, .spacing = 0.32F, .count = 5U, .size = 0.085F, .spread = 1.0F, .rise = 0.17F, .lead = 0.1F, .life = 0.09F, .shed = 0.16F, .collar = 2.0F, .bark = 0.0009F}, .radius = 0.17F, .taper = 0.011F, .eccentricity = 0.1F, .sweep = 0.008F, .sweep_span = 0.9F};
PRESET material_stem material_stem_limby = {.years = material_years_even,
    .swells = {.amplitude = 0.006F, .wavelength = 0.09F, .hinge = 0.25F, .persistence = 0.09F, .roughness = 0.5F, .octaves = 4U},
    .branches = {.color = {0.13F, 0.06F, 0.028F, 0.7F}, .spacing = 0.5F, .count = 2U, .size = 0.13F, .spread = 1.4F, .rise = 0.5F, .lead = 0.1F, .life = 0.14F, .shed = 0.3F, .collar = 3.0F, .bark = 0.0012F}, .radius = 0.3F, .taper = 0.012F, .eccentricity = 0.18F, .sweep = 0.016F, .sweep_span = 0.8F};
PRESET material_stem material_stem_forked = {.years = material_years_even,
    .swells = {.amplitude = 0.005F, .wavelength = 0.08F, .hinge = 0.2F, .persistence = 0.08F, .roughness = 0.5F, .octaves = 4U},
    .branches = {.spacing = 3.0F, .count = 1U, .size = 0.92F, .rise = 1.12F, .life = 5.0F, .shed = 5.0F, .collar = 0.8F}, .radius = 0.3F, .taper = 0.01F, .eccentricity = 0.1F, .sweep = 0.01F, .sweep_span = 0.9F};

// --- [GRAIN]

PRESET material_fibers material_fibers_clean = {.bundle = 0.0007F, .length = 0.05F, .contrast = 0.09F, .fray = 0.00016F, .swelling = 0.00001F, .roughness = 0.4F, .slope = 0.3F, .luster = 0.6F, .variety = 0.1F, .clouding = 0.06F, .cloud = 0.05F};
PRESET material_log_grain material_log_grain_straight = {.waves = {.amplitude = 0.0008F, .wavelength = 0.1F, .hinge = 0.08F, .persistence = 0.08F, .bearing = 1.5708F, .octaves = 1U}, .fibers = material_fibers_clean};
PRESET material_log_grain material_log_grain_curly = {.waves = {.amplitude = 0.0011F, .wavelength = 0.013F, .hinge = 0.05F, .persistence = 0.12F, .bearing = 1.5708F, .roughness = 0.35F, .octaves = 2U}, .fibers = material_fibers_clean};
PRESET material_log_grain material_log_grain_quilted = {.waves = {.amplitude = 0.0042F, .wavelength = 0.045F, .hinge = 0.03F, .persistence = 0.05F, .bearing = 1.5708F, .cuspation = 0.3F, .roughness = 0.4F, .octaves = 2U},
    .direction = 1.4F, .fibers = material_fibers_clean};
PRESET material_log_grain material_log_grain_birdseye = {.waves = {.amplitude = 0.0016F, .wavelength = 0.05F, .hinge = 0.06F, .persistence = 0.12F, .bearing = 1.5708F, .roughness = 0.4F, .octaves = 2U},
    .buds = {.spacing = 0.011F, .share = 0.42F, .size = 0.0042F, .depth = 0.003F, .core = 0.1F, .cluster = 0.06F, .clustering = 0.6F}, .fibers = material_fibers_clean};
PRESET material_log_grain material_log_grain_burl = {.waves = {.amplitude = 0.009F, .wavelength = 0.05F, .hinge = 0.045F, .persistence = 0.05F, .bearing = 1.5708F, .roughness = 0.5F, .octaves = 4U},
    .buds = {.spacing = 0.004F, .share = 0.3F, .size = 0.0036F, .depth = 0.003F, .core = 0.6F, .cluster = 0.04F, .clustering = 1.6F},
    .direction = 0.8F, .fibers = material_fibers_clean};

// --- [TIMBER]

PRESET material_timber material_timber_oak = {.boards = material_units_plank_floor, .profile = material_joint_floor, .sawing = material_sawing_plain, .wood = {.wood = material_log_anatomy_oak, .stem = material_stem_broadleaf, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_brushed, .oiling = material_oiling_hardwax, .joint = {0.030F, 0.020F, 0.013F, 0.9F}};
PRESET material_timber material_timber_oak_quarter = {.boards = material_units_plank_floor, .profile = material_joint_floor, .sawing = material_sawing_quarter, .wood = {.wood = material_log_anatomy_oak, .stem = material_stem_broadleaf, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_planed, .oiling = material_oiling_hardwax, .joint = {0.030F, 0.020F, 0.013F, 0.9F}};
PRESET material_timber material_timber_oak_rift = {.boards = material_units_plank_floor, .profile = material_joint_floor, .sawing = material_sawing_rift, .wood = {.wood = material_log_anatomy_oak, .stem = material_stem_broadleaf, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_planed, .oiling = material_oiling_hardwax, .joint = {0.030F, 0.020F, 0.013F, 0.9F}};
PRESET material_timber material_timber_oak_scraped = {.boards = material_units_plank_floor, .profile = material_joint_floor, .sawing = material_sawing_plain, .wood = {.wood = material_log_anatomy_oak, .stem = material_stem_limby, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_scraped, .oiling = material_oiling_linseed, .joint = {0.030F, 0.020F, 0.013F, 0.9F}};
PRESET material_timber material_timber_oak_carved = {.sawing = material_sawing_plain, .wood = {.wood = material_log_anatomy_oak, .stem = material_stem_broadleaf, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_carved, .oiling = material_oiling_linseed};
PRESET material_timber material_timber_oak_limed = {.boards = material_units_plank_floor, .profile = material_joint_floor, .sawing = material_sawing_plain, .wood = {.wood = material_log_anatomy_oak, .stem = material_stem_broadleaf, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_brushed, .oiling = material_oiling_limed, .joint = {0.030F, 0.020F, 0.013F, 0.9F}};
PRESET material_timber material_timber_oak_herringbone = {.boards = material_units_herringbone, .profile = material_joint_floor, .sawing = material_sawing_plain, .wood = {.wood = material_log_anatomy_oak, .stem = material_stem_broadleaf, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_planed, .oiling = material_oiling_hardwax, .joint = {0.030F, 0.020F, 0.013F, 0.9F}};
PRESET material_timber material_timber_oak_basket = {.boards = material_units_basket, .profile = material_joint_floor, .sawing = material_sawing_plain, .wood = {.wood = material_log_anatomy_oak, .stem = material_stem_broadleaf, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_planed, .oiling = material_oiling_hardwax, .joint = {0.030F, 0.020F, 0.013F, 0.9F}};
PRESET material_timber material_timber_oak_blocks = {.boards = material_units_blocks, .profile = material_joint_floor, .sawing = material_sawing_end, .wood = {.wood = material_log_anatomy_oak, .stem = material_stem_broadleaf, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_sanded, .oiling = material_oiling_linseed, .joint = {0.030F, 0.020F, 0.013F, 0.9F}};
PRESET material_timber material_timber_oak_end = {.sawing = material_sawing_end, .wood = {.wood = material_log_anatomy_oak, .stem = material_stem_broadleaf, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_sanded};
PRESET material_timber material_timber_ash = {.sawing = material_sawing_crown_book, .wood = {.wood = material_log_anatomy_ash, .stem = material_stem_broadleaf, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_sanded, .oiling = material_oiling_hardwax};
PRESET material_timber material_timber_teak = {.boards = material_units_plank_floor, .profile = material_joint_floor, .sawing = material_sawing_plain, .wood = {.wood = material_log_anatomy_teak, .stem = material_stem_tropical, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_planed, .oiling = material_oiling_linseed, .joint = {0.030F, 0.020F, 0.013F, 0.9F}};
PRESET material_timber material_timber_walnut = {.boards = material_units_plank_floor, .profile = material_joint_floor, .sawing = material_sawing_plain, .wood = {.wood = material_log_anatomy_walnut, .stem = material_stem_broadleaf, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_planed, .oiling = material_oiling_linseed, .joint = {0.030F, 0.020F, 0.013F, 0.9F}};
PRESET material_timber material_timber_walnut_book = {.sawing = material_sawing_crown_book, .wood = {.wood = material_log_anatomy_walnut, .stem = material_stem_broadleaf, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_sanded, .oiling = material_oiling_linseed};
PRESET material_timber material_timber_walnut_burl = {.sawing = material_sawing_crown_box, .wood = {.wood = material_log_anatomy_walnut, .stem = material_stem_broadleaf, .grain = material_log_grain_burl, .trees = 12U}, .tooling = material_tooling_sanded, .oiling = material_oiling_linseed};
PRESET material_timber material_timber_walnut_crotch = {.sawing = material_sawing_center, .wood = {.wood = material_log_anatomy_walnut, .stem = material_stem_forked, .grain = material_log_grain_curly, .trees = 12U}, .tooling = material_tooling_sanded, .oiling = material_oiling_linseed};
PRESET material_timber material_timber_maple = {.boards = material_units_plank_floor, .profile = material_joint_floor, .sawing = material_sawing_plain, .wood = {.wood = material_log_anatomy_maple, .stem = material_stem_broadleaf, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_planed, .oiling = material_oiling_hardwax, .joint = {0.030F, 0.020F, 0.013F, 0.9F}};
PRESET material_timber material_timber_maple_curly = {.sawing = material_sawing_quarter, .wood = {.wood = material_log_anatomy_maple, .stem = material_stem_broadleaf, .grain = material_log_grain_curly, .trees = 12U}, .tooling = material_tooling_sanded, .oiling = material_oiling_linseed};
PRESET material_timber material_timber_maple_quilted = {.sawing = material_sawing_plain, .wood = {.wood = material_log_anatomy_maple, .stem = material_stem_broadleaf, .grain = material_log_grain_quilted, .trees = 12U}, .tooling = material_tooling_sanded, .oiling = material_oiling_linseed};
PRESET material_timber material_timber_maple_birdseye = {.sawing = material_sawing_plain, .wood = {.wood = material_log_anatomy_maple, .stem = material_stem_broadleaf, .grain = material_log_grain_birdseye, .trees = 12U}, .tooling = material_tooling_sanded, .oiling = material_oiling_linseed};
PRESET material_timber material_timber_cherry = {.boards = material_units_plank_floor, .profile = material_joint_floor, .sawing = material_sawing_plain, .wood = {.wood = material_log_anatomy_cherry, .stem = material_stem_broadleaf, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_planed, .oiling = material_oiling_linseed, .joint = {0.030F, 0.020F, 0.013F, 0.9F}};
PRESET material_timber material_timber_birch = {.sawing = material_sawing_rotary, .wood = {.wood = material_log_anatomy_birch, .stem = material_stem_broadleaf, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_sanded};
PRESET material_timber material_timber_beech = {.boards = material_units_plank_floor, .profile = material_joint_floor, .sawing = material_sawing_plain, .wood = {.wood = material_log_anatomy_beech, .stem = material_stem_broadleaf, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_planed, .oiling = material_oiling_hardwax, .joint = {0.030F, 0.020F, 0.013F, 0.9F}};
PRESET material_timber material_timber_mahogany = {.boards = material_units_plank_floor, .profile = material_joint_floor, .sawing = material_sawing_quarter, .wood = {.wood = material_log_anatomy_mahogany, .stem = material_stem_tropical, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_planed, .oiling = material_oiling_linseed, .joint = {0.030F, 0.020F, 0.013F, 0.9F}};
PRESET material_timber material_timber_sapele = {.boards = material_units_plank_floor, .profile = material_joint_floor, .sawing = material_sawing_quarter, .wood = {.wood = material_log_anatomy_sapele, .stem = material_stem_tropical, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_sanded, .oiling = material_oiling_linseed, .joint = {0.030F, 0.020F, 0.013F, 0.9F}};
PRESET material_timber material_timber_wenge = {.boards = material_units_plank_floor, .profile = material_joint_floor, .sawing = material_sawing_quarter, .wood = {.wood = material_log_anatomy_wenge, .stem = material_stem_tropical, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_planed, .oiling = material_oiling_hardwax, .joint = {0.030F, 0.020F, 0.013F, 0.9F}};
PRESET material_timber material_timber_ebony = {.boards = material_units_plank_floor, .profile = material_joint_floor, .sawing = material_sawing_plain, .wood = {.wood = material_log_anatomy_ebony, .stem = material_stem_tropical, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_sanded, .oiling = material_oiling_linseed, .joint = {0.030F, 0.020F, 0.013F, 0.9F}};
PRESET material_timber material_timber_rosewood = {.sawing = material_sawing_crown_book, .wood = {.wood = material_log_anatomy_rosewood, .stem = material_stem_tropical, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_sanded, .oiling = material_oiling_linseed};
PRESET material_timber material_timber_zebrawood = {.boards = material_units_plank_floor, .profile = material_joint_floor, .sawing = material_sawing_quarter, .wood = {.wood = material_log_anatomy_zebrawood, .stem = material_stem_tropical, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_sanded, .oiling = material_oiling_hardwax, .joint = {0.030F, 0.020F, 0.013F, 0.9F}};
PRESET material_timber material_timber_pine = {.boards = material_units_plank_floor, .profile = material_joint_floor, .sawing = material_sawing_plain, .wood = {.wood = material_log_anatomy_pine, .stem = material_stem_conifer, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_planed, .joint = {0.030F, 0.020F, 0.013F, 0.9F}};
PRESET material_timber material_timber_pine_end = {.sawing = material_sawing_end, .wood = {.wood = material_log_anatomy_pine, .stem = material_stem_conifer, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_sanded};
PRESET material_timber material_timber_spruce = {.boards = material_units_plank_floor, .profile = material_joint_floor, .sawing = material_sawing_plain, .wood = {.wood = material_log_anatomy_spruce, .stem = material_stem_conifer, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_bandsawn, .joint = {0.030F, 0.020F, 0.013F, 0.9F}};
PRESET material_timber material_timber_larch = {.boards = material_units_cladding, .profile = material_joint_cladding, .sawing = material_sawing_plain, .wood = {.wood = material_log_anatomy_larch, .stem = material_stem_conifer, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_bandsawn, .greying = material_greying_fresh, .joint = {0.030F, 0.020F, 0.013F, 0.9F}};
PRESET material_timber material_timber_larch_silvered = {.boards = material_units_cladding, .profile = material_joint_cladding, .sawing = material_sawing_plain, .wood = {.wood = material_log_anatomy_larch, .stem = material_stem_conifer, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_bandsawn, .greying = material_greying_silver, .joint = {0.030F, 0.020F, 0.013F, 0.9F}};
PRESET material_timber material_timber_larch_charred = {.boards = material_units_cladding, .profile = material_joint_cladding, .sawing = material_sawing_plain, .wood = {.wood = material_log_anatomy_larch, .stem = material_stem_conifer, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_brushed, .charring = material_charring_brushed, .joint = {0.030F, 0.020F, 0.013F, 0.9F}};
PRESET material_timber material_timber_cedar = {.boards = material_units_plank_floor, .profile = material_joint_floor, .sawing = material_sawing_rift, .wood = {.wood = material_log_anatomy_cedar, .stem = material_stem_conifer, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_planed, .oiling = material_oiling_hardwax, .joint = {0.030F, 0.020F, 0.013F, 0.9F}};
PRESET material_timber material_timber_cedar_charred = {.boards = material_units_cladding, .profile = material_joint_cladding, .sawing = material_sawing_plain, .wood = {.wood = material_log_anatomy_cedar, .stem = material_stem_conifer, .grain = material_log_grain_straight, .trees = 12U}, .tooling = material_tooling_planed, .charring = material_charring_alligator, .joint = {0.030F, 0.020F, 0.013F, 0.9F}};
