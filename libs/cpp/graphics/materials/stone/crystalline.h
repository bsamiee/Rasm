#pragma once

#include "../structure/crystals.h"
#include "../structure/layering.h"
#include "finish.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_crystal_grain {
    float mottle PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Spread of tone inside a crystal") USUAL(0.0F, 0.6F);
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between tones across the crystal, 0 for a crystal of one tone");
    float length PARAMETER(parameter_unit_one, 1.0F, 50.0F, "Distance between tones along the crystal over that across it");
    float strings PARAMETER(parameter_unit_one, -1.0F, 4.0F, "Change of tone on strings of a second phase unmixed inside the crystal");
    float width PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the crystal those strings take");
} material_crystal_grain;

typedef struct material_crystal_planes {
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between the planes, 0 for none");
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of an opened plane");
    float tone PARAMETER(parameter_unit_one, -1.0F, 4.0F, "Change of tone on an opened plane, darker below 0 and lighter above");
    float bend PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Wander of a plane over the distance between them, 0 for the flat planes of a cleavage");
    float turn PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Turn of the lattice from one side of a plane to the other");
} material_crystal_planes;

typedef struct material_rock_mineral {
    simd_float4 color COLOR("Color of the crystal, linear Rec.709, and the spread of its tone between crystals");
    simd_float4 core COLOR("Color at the nucleus and its mean weight, each crystal zoning outward from it by its own amount");
    simd_float4 radius MEANING("Mean free path per channel in meters, and the share of light that travels it");
    simd_float4 luster COLOR("Color of light returned by planes inside the crystal, and the share they return when they face it");
    simd_float4 luster_core COLOR("Color of that light at the nucleus and its mean weight, drawn again for each crystal");
    material_crystal_grain grain;
    material_crystal_planes cleavage;
    material_crystal_planes crossing;
    float luster_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the planes that return it") USUAL(0.1F, 0.5F);
    float ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction") USUAL(1.4F, 2.5F);
    float gloss PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness the best polish leaves") USUAL(0.02F, 0.3F);
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the wear a face takes from it");
    float rim PARAMETER(parameter_unit_one, -1.0F, 4.0F, "Change of tone where the crystal meets the next");
    float rim_width PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of that rim");
} material_rock_mineral;

typedef struct ROLE(substance, 0.3F) material_crystalline {
    material_crystals growth;
    material_rock_mineral minerals[material_crystal_phases];
    material_layering layering;
    material_stone_finish finish;
    float banding PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Weight of the layers in the enrichment that draws minerals together, 0 for a rock without layers");
    STAGE
} material_crystalline;

// --- [PRESETS] -------------------------------------------------------------------------

#define ROUNDED .nucleation = 0.6F, .aspect = {0.95F, 0.85F}, .faceting = 0.1F, .raggedness = 0.15F
#define INTERSTITIAL .nucleation = 0.7F, .aspect = {0.9F, 0.8F}, .faceting = 0.2F, .raggedness = 0.3F
#define TABULAR .nucleation = 0.6F, .aspect = {0.65F, 0.5F}, .faceting = 0.7F, .raggedness = 0.25F
#define PHENOCRYST .nucleation = 0.4F, .aspect = {0.6F, 0.45F}, .faceting = 0.9F, .raggedness = 0.1F
#define LATH .nucleation = 0.6F, .aspect = {0.35F, 0.2F}, .faceting = 0.9F, .raggedness = 0.15F
#define FLAKE .nucleation = 0.4F, .aspect = {0.8F, 0.35F}, .faceting = 0.5F, .raggedness = 0.4F
#define SHARD .nucleation = 0.2F, .aspect = {0.8F, 0.6F}, .faceting = 1.0F, .raggedness = 0.12F

#define MICA(red, green, blue) \
    {.color = {red, green, blue, 0.35F}, .radius = {5.0e-5F, 5.0e-5F, 5.0e-5F, 0.0F}, .luster = {0.35F, 0.3F, 0.24F, 0.3F}, .grain = {.mottle = 0.35F, .pitch = 0.0005F, .length = 3.0F}, .cleavage = {.pitch = 0.0004F, .width = 3.0e-5F, .tone = 1.2F}, .luster_roughness = 0.25F, .ior = 1.6F, .gloss = 0.16F, .softness = 1.0F}
#define PYROXENE(red, green, blue) \
    {.color = {red, green, blue, 0.35F}, .radius = {5.0e-5F, 5.0e-5F, 5.0e-5F, 0.0F}, .luster = {0.3F, 0.28F, 0.25F, 0.08F}, .grain = {.mottle = 0.25F, .pitch = 0.0005F, .length = 2.0F}, .cleavage = {.pitch = 0.0005F, .width = 2.0e-5F, .tone = 0.5F}, .luster_roughness = 0.25F, .ior = 1.69F, .gloss = 0.06F, .softness = 0.4F}
#define QUARTZ(red, green, blue, spread) \
    {.color = {red, green, blue, spread}, .core = {1.45F * red, 1.45F * green, 1.45F * blue, 0.4F}, .radius = {0.003F, 0.003F, 0.0028F, 0.6F}, .grain = {.mottle = 0.45F, .pitch = 0.0022F, .length = 1.0F}, .cleavage = {.pitch = 0.0016F, .width = 3.0e-5F, .tone = 0.5F, .bend = 0.3F}, .crossing = {.pitch = 0.0021F, .width = 3.0e-5F, .tone = 0.5F, .bend = 0.3F}, .ior = 1.544F, .gloss = 0.03F, .rim = 0.35F, .rim_width = 8.0e-5F}
#define PLAGIOCLASE(red, green, blue, inner_red, inner_green, inner_blue) \
    {.color = {red, green, blue, 0.14F}, .core = {inner_red, inner_green, inner_blue, 0.6F}, .radius = {9.0e-4F, 8.0e-4F, 7.0e-4F, 0.5F}, .luster = {0.8F, 0.8F, 0.78F, 0.1F}, .grain = {.mottle = 0.35F, .pitch = 0.0009F, .length = 1.5F, .strings = -0.18F, .width = 0.12F}, .cleavage = {.pitch = 0.0012F, .width = 5.0e-5F, .tone = -0.15F}, .crossing = {.pitch = 0.0004F, .turn = 0.12F}, .luster_roughness = 0.25F, .ior = 1.54F, .gloss = 0.05F, .softness = 0.15F, .rim = -0.18F, .rim_width = 8.0e-5F}
#define ORTHOCLASE(red, green, blue, inner_red, inner_green, inner_blue) \
    {.color = {red, green, blue, 0.16F}, .core = {inner_red, inner_green, inner_blue, 0.4F}, .radius = {0.0011F, 8.0e-4F, 6.0e-4F, 0.5F}, .luster = {0.8F, 0.75F, 0.7F, 0.1F}, .grain = {.mottle = 0.45F, .pitch = 0.0012F, .length = 6.0F, .strings = 0.25F, .width = 0.25F}, .cleavage = {.pitch = 0.0011F, .width = 5.0e-5F, .tone = 0.4F, .bend = 0.1F}, .crossing = {.pitch = 0.008F, .width = 1.0e-4F, .tone = 0.8F, .bend = 0.3F, .turn = 0.2F}, .luster_roughness = 0.25F, .ior = 1.522F, .gloss = 0.05F, .softness = 0.15F, .rim = -0.18F, .rim_width = 8.0e-5F}
#define LARVIKITE(red, green, blue, bright, flash_red, flash_green, flash_blue, flash) \
    {.color = {red, green, blue, 0.28F}, .core = {bright * red, bright * green, bright * blue, 0.4F}, .radius = {0.0012F, 0.0012F, 0.0014F, 0.4F}, .luster = {flash_red, flash_green, flash_blue, flash}, .luster_core = {0.72F, 0.84F, 0.86F, 0.6F}, .grain = {.mottle = 0.9F, .pitch = 0.0013F, .length = 7.0F, .strings = -0.4F, .width = 0.22F}, .cleavage = {.pitch = 0.0008F, .width = 1.0e-4F, .tone = -0.55F, .bend = 0.15F}, .crossing = {.pitch = 0.006F, .turn = 0.1F}, .luster_roughness = 0.38F, .ior = 1.53F, .gloss = 0.05F, .softness = 0.15F, .rim = -0.45F, .rim_width = 1.2e-4F}
#define ORE {.color = {0.022F, 0.022F, 0.024F, 0.2F}, .radius = {2.0e-5F, 2.0e-5F, 2.0e-5F, 0.0F}, .luster = {0.45F, 0.44F, 0.42F, 0.5F}, .luster_roughness = 0.2F, .ior = 2.4F, .gloss = 0.06F}
#define GARNET(red, green, blue) {.color = {red, green, blue, 0.35F}, .radius = {4.0e-4F, 1.0e-4F, 1.0e-4F, 0.4F}, .grain = {.mottle = 0.6F, .pitch = 0.0009F, .length = 1.0F, .strings = -0.6F, .width = 0.12F}, .ior = 1.8F, .gloss = 0.05F, .rim = -0.5F, .rim_width = 2.5e-4F}
#define GROUNDMASS(red, green, blue) {.color = {red, green, blue, 0.35F}, .radius = {1.5e-4F, 6.0e-5F, 6.0e-5F, 0.3F}, .ior = 1.56F, .gloss = 0.05F, .softness = 0.1F}

#define POLISHED .finish = {.roughness = 0.03F, .swell_pitch = 0.02F, .easing = 0.0002F}
#define FOLIATED(contrast_, thickness_, folding, lean, trend, block) \
    .layering = {.folds = {{.amplitude = 0.012F * folding, .wavelength = 0.11F, .hinge = 0.35F, .persistence = 0.08F, .vergence = 0.8F, .roughness = 0.45F, .octaves = 3U}, {.amplitude = 0.05F * folding, .wavelength = 0.55F, .hinge = 1.2F, .persistence = 0.5F, .bearing = 0.4F, .vergence = 0.6F, .roughness = 0.4F, .octaves = 2U}}, \
        .beds = {.thickness = 1.0F, .extent = 1.0F}, \
        .laminae = {.contrast = {contrast_, 0.0F, 0.0F, 0.0F}, .coherence = {0.3F, 0.0F, 0.0F, 0.0F}, .thickness = thickness_, .variation = 1.0F, .correlation = 0.3F, .extent = 24.0F, .pinching = 1.0F, .gradation = 0.35F, .doublings = 6U, .seed = 1U}, \
        .inclination = lean, .azimuth = trend, .seed = block}

PRESET material_crystalline material_crystalline_bianco_sardo = {
    .growth = {.phases = {{.share = 0.09F, .size = 0.0006F, .spread = 0.75F, FLAKE, .affinity = 2.0F},
                   {.share = 0.32F, .size = 0.0027F, .spread = 0.6F, TABULAR, .affinity = -0.3F, .generation = 1U},
                   {.share = 0.23F, .size = 0.0054F, .spread = 0.55F, TABULAR, .affinity = -0.3F, .generation = 1U},
                   {.share = 0.35F, .size = 0.0031F, .spread = 0.55F, INTERSTITIAL, .affinity = 0.7F, .generation = 1U}},
        .domain = 0.007F, .clustering = 0.7F, .merging = 1.5e-4F, .count = 4U, .confluent = 1U, .seed = 11U},
    .minerals = {MICA(0.012F, 0.013F, 0.013F), PLAGIOCLASE(0.60F, 0.585F, 0.605F, 0.49F, 0.48F, 0.48F), ORTHOCLASE(0.52F, 0.49F, 0.43F, 0.57F, 0.55F, 0.51F), QUARTZ(0.20F, 0.19F, 0.19F, 0.38F)},
    POLISHED,
};

PRESET material_crystalline material_crystalline_rosa_porrino = {
    .growth = {.phases = {{.share = 0.055F, .size = 0.0014F, .spread = 0.7F, FLAKE, .affinity = 1.6F},
                   {.share = 0.24F, .size = 0.015F, .spread = 0.45F, PHENOCRYST, .affinity = -0.3F, .generation = 1U},
                   {.share = 0.18F, .size = 0.0036F, .spread = 0.55F, TABULAR, .affinity = -0.2F, .generation = 2U},
                   {.share = 0.17F, .size = 0.0056F, .spread = 0.5F, TABULAR, .affinity = -0.4F, .generation = 2U},
                   {.share = 0.355F, .size = 0.0052F, .spread = 0.5F, INTERSTITIAL, .affinity = 0.7F, .generation = 2U}},
        .domain = 0.013F, .clustering = 0.7F, .merging = 1.5e-4F, .count = 5U, .confluent = 1U, .seed = 5U},
    .minerals = {MICA(0.012F, 0.012F, 0.012F), ORTHOCLASE(0.47F, 0.215F, 0.14F, 0.60F, 0.36F, 0.26F), PLAGIOCLASE(0.63F, 0.575F, 0.49F, 0.46F, 0.44F, 0.33F), ORTHOCLASE(0.45F, 0.20F, 0.13F, 0.57F, 0.33F, 0.24F), QUARTZ(0.14F, 0.13F, 0.13F, 0.4F)},
    POLISHED,
};

PRESET material_crystalline material_crystalline_baltic_brown = {
    .growth = {.phases = {{.share = 0.08F, .size = 0.0006F, .spread = 0.7F, FLAKE, .affinity = 1.4F},
                   {.share = 0.36F, .size = 0.017F, .spread = 0.5F, .nucleation = 0.6F, .aspect = {0.9F, 0.8F}, .faceting = 0.3F, .raggedness = 0.3F, .affinity = -0.2F, .mantle = 0.07F, .overgrowth = 2U, .generation = 1U},
                   {.share = 0.07F, .size = 0.0018F, .spread = 0.6F, TABULAR, .generation = 2U},
                   {.share = 0.21F, .size = 0.0017F, .spread = 0.7F, TABULAR, .affinity = -1.0F, .generation = 2U},
                   {.share = 0.15F, .size = 0.0030F, .spread = 0.5F, ROUNDED, .affinity = 0.6F, .generation = 2U},
                   {.share = 0.13F, .size = 0.0012F, .spread = 0.7F, FLAKE, .affinity = 1.2F, .generation = 2U}},
        .domain = 0.009F, .clustering = 0.8F, .merging = 1.2e-4F, .count = 6U, .confluent = 1U, .seed = 3U},
    .minerals = {MICA(0.016F, 0.012F, 0.009F), ORTHOCLASE(0.24F, 0.14F, 0.06F, 0.44F, 0.29F, 0.135F), PLAGIOCLASE(0.22F, 0.17F, 0.105F, 0.30F, 0.24F, 0.16F), ORTHOCLASE(0.23F, 0.135F, 0.06F, 0.42F, 0.28F, 0.13F), QUARTZ(0.024F, 0.015F, 0.012F, 0.5F), MICA(0.010F, 0.010F, 0.008F)},
    POLISHED,
};

PRESET material_crystalline material_crystalline_blue_pearl = {
    .growth = {.phases = {{.share = 0.05F, .size = 0.001F, .spread = 0.7F, INTERSTITIAL, .affinity = 1.2F},
                   {.share = 0.09F, .size = 0.0022F, .spread = 0.65F, INTERSTITIAL, .affinity = 1.2F},
                   {.share = 0.56F, .size = 0.017F, .spread = 0.5F, TABULAR, .alignment = 0.55F, .affinity = 0.2F, .generation = 1U},
                   {.share = 0.23F, .size = 0.007F, .spread = 0.6F, TABULAR, .alignment = 0.55F, .affinity = 0.2F, .generation = 1U},
                   {.share = 0.07F, .size = 0.004F, .spread = 0.6F, TABULAR, .alignment = 0.3F, .affinity = -0.6F, .generation = 1U}},
        .domain = 0.04F, .clustering = 0.7F, .swing = 1.4F, .merging = 1.0e-4F, .count = 5U, .confluent = 1U, .seed = 7U},
    .minerals = {ORE, PYROXENE(0.006F, 0.006F, 0.007F), LARVIKITE(0.017F, 0.026F, 0.027F, 1.6F, 0.08F, 0.24F, 0.68F, 0.95F), LARVIKITE(0.024F, 0.033F, 0.036F, 1.8F, 0.18F, 0.38F, 0.74F, 0.9F), LARVIKITE(0.032F, 0.025F, 0.021F, 1.6F, 0.42F, 0.34F, 0.26F, 0.35F)},
    POLISHED,
};

PRESET material_crystalline material_crystalline_kashmir_white = {
    .growth = {.phases = {{.share = 0.012F, .size = 0.0015F, .spread = 0.5F, INTERSTITIAL, .affinity = 2.2F},
                   {.share = 0.008F, .size = 0.0004F, .spread = 0.6F, FLAKE, .alignment = 0.5F, .affinity = 2.4F},
                   {.share = 0.42F, .size = 0.0014F, .spread = 0.6F, TABULAR, .alignment = 0.4F, .affinity = -0.3F, .generation = 1U},
                   {.share = 0.25F, .size = 0.0014F, .spread = 0.6F, TABULAR, .affinity = -0.3F, .generation = 1U},
                   {.share = 0.31F, .size = 0.0014F, .spread = 0.6F, INTERSTITIAL, .alignment = 0.7F, .affinity = 0.6F, .generation = 1U}},
        .domain = 0.005F, .clustering = 0.9F, .merging = 2.5e-4F, .count = 5U, .confluent = 1U, .seed = 9U},
    .minerals = {GARNET(0.155F, 0.030F, 0.031F), MICA(0.075F, 0.085F, 0.095F), ORTHOCLASE(0.66F, 0.63F, 0.58F, 0.50F, 0.46F, 0.37F), PLAGIOCLASE(0.71F, 0.68F, 0.63F, 0.60F, 0.56F, 0.49F), QUARTZ(0.55F, 0.54F, 0.52F, 0.08F)},
    FOLIATED(0.7F, 0.003F, 0.35F, 1.5F, 1.5708F, 6U),
    POLISHED,
    .banding = 0.8F,
};

PRESET material_crystalline material_crystalline_absolute_black = {
    .growth = {.phases = {{.share = 0.05F, .size = 0.00035F, .spread = 0.4F, ROUNDED},
                   {.share = 0.50F, .size = 0.001F, .spread = 0.45F, LATH, .generation = 1U},
                   {.share = 0.45F, .size = 0.001F, .spread = 0.35F, INTERSTITIAL, .generation = 2U}},
        .count = 3U, .confluent = 1U, .seed = 13U},
    .minerals = {ORE, PLAGIOCLASE(0.0125F, 0.013F, 0.0135F, 0.022F, 0.023F, 0.024F), PYROXENE(0.0055F, 0.0058F, 0.006F)},
    POLISHED,
};

PRESET material_crystalline material_crystalline_black_galaxy = {
    .growth = {.phases = {{.share = 0.02F, .size = 0.0011F, .spread = 0.75F, FLAKE},
                   {.share = 0.03F, .size = 0.0004F, .spread = 0.4F, ROUNDED},
                   {.share = 0.55F, .size = 0.0017F, .spread = 0.45F, LATH, .generation = 1U},
                   {.share = 0.40F, .size = 0.0015F, .spread = 0.4F, INTERSTITIAL, .generation = 2U}},
        .count = 4U, .confluent = 1U, .seed = 17U},
    .minerals = {{.color = {0.10F, 0.055F, 0.02F, 0.4F}, .radius = {1.0e-4F, 8.0e-5F, 5.0e-5F, 0.0F}, .luster = {0.85F, 0.62F, 0.30F, 0.85F}, .grain = {.mottle = 0.6F, .pitch = 0.0004F, .length = 5.0F}, .cleavage = {.pitch = 0.00025F, .width = 3.0e-5F, .tone = -0.4F}, .luster_roughness = 0.3F, .ior = 1.68F, .gloss = 0.05F, .softness = 0.4F},
        ORE, PLAGIOCLASE(0.0115F, 0.011F, 0.0105F, 0.021F, 0.020F, 0.019F), PYROXENE(0.005F, 0.0048F, 0.0045F)},
    POLISHED,
};

PRESET material_crystalline material_crystalline_imperial_porphyry = {
    .growth = {.phases = {{.share = 0.03F, .size = 0.001F, .spread = 0.5F, LATH},
                   {.share = 0.22F, .size = 0.0021F, .spread = 0.8F, PHENOCRYST, .generation = 1U},
                   {.share = 0.75F, .size = 0.00022F, .spread = 0.35F, INTERSTITIAL, .generation = 2U}},
        .count = 3U, .confluent = 1U, .seed = 19U},
    .minerals = {PYROXENE(0.012F, 0.010F, 0.010F), PLAGIOCLASE(0.56F, 0.40F, 0.35F, 0.46F, 0.28F, 0.24F), GROUNDMASS(0.100F, 0.022F, 0.024F)},
    POLISHED,
};

PRESET material_crystalline material_crystalline_quartz_porphyry = {
    .growth = {.phases = {{.share = 0.05F, .size = 0.0014F, .spread = 0.5F, FLAKE},
                   {.share = 0.16F, .size = 0.0065F, .spread = 0.6F, PHENOCRYST, .generation = 1U},
                   {.share = 0.07F, .size = 0.0034F, .spread = 0.5F, PHENOCRYST, .generation = 1U},
                   {.share = 0.10F, .size = 0.0028F, .spread = 0.5F, ROUNDED, .generation = 1U},
                   {.share = 0.62F, .size = 0.00025F, .spread = 0.35F, INTERSTITIAL, .generation = 2U}},
        .count = 5U, .confluent = 1U, .seed = 21U},
    .minerals = {MICA(0.012F, 0.010F, 0.009F), ORTHOCLASE(0.46F, 0.16F, 0.075F, 0.52F, 0.24F, 0.13F), PLAGIOCLASE(0.40F, 0.36F, 0.24F, 0.34F, 0.28F, 0.17F), QUARTZ(0.055F, 0.045F, 0.042F, 0.4F), GROUNDMASS(0.125F, 0.066F, 0.046F)},
    POLISHED,
};

PRESET material_crystalline material_crystalline_charcoal_gneiss = {
    .growth = {.phases = {{.share = 0.03F, .size = 0.0013F, .spread = 0.5F, ROUNDED, .affinity = 0.6F},
                   {.share = 0.27F, .size = 0.001F, .spread = 0.45F, FLAKE, .alignment = 0.9F, .affinity = 1.5F, .generation = 1U},
                   {.share = 0.22F, .size = 0.0012F, .spread = 0.35F, TABULAR, .alignment = 0.5F, .affinity = -0.2F, .generation = 1U},
                   {.share = 0.24F, .size = 0.0014F, .spread = 0.35F, TABULAR, .alignment = 0.6F, .affinity = -1.0F, .generation = 1U},
                   {.share = 0.24F, .size = 0.0014F, .spread = 0.35F, INTERSTITIAL, .alignment = 0.8F, .affinity = -0.6F, .generation = 1U}},
        .domain = 0.02F, .clustering = 0.3F, .count = 5U, .confluent = 1U, .seed = 23U},
    .minerals = {GARNET(0.055F, 0.018F, 0.017F), MICA(0.014F, 0.012F, 0.012F), ORTHOCLASE(0.080F, 0.052F, 0.050F, 0.12F, 0.085F, 0.082F), PLAGIOCLASE(0.12F, 0.132F, 0.155F, 0.18F, 0.19F, 0.21F), QUARTZ(0.072F, 0.077F, 0.088F, 0.2F)},
    FOLIATED(0.95F, 0.0035F, 1.0F, 1.45F, 1.32F, 6U),
    POLISHED,
    .banding = 1.0F,
};

PRESET material_crystalline material_crystalline_migmatite = {
    .growth = {.phases = {{.share = 0.03F, .size = 0.003F, .spread = 0.5F, ROUNDED, .affinity = 0.8F},
                   {.share = 0.24F, .size = 0.0013F, .spread = 0.5F, FLAKE, .alignment = 0.85F, .affinity = 2.4F, .generation = 1U},
                   {.share = 0.30F, .size = 0.0045F, .spread = 0.6F, TABULAR, .alignment = 0.2F, .affinity = -1.2F, .generation = 1U},
                   {.share = 0.20F, .size = 0.0025F, .spread = 0.5F, TABULAR, .alignment = 0.4F, .affinity = -0.4F, .generation = 1U},
                   {.share = 0.23F, .size = 0.003F, .spread = 0.5F, INTERSTITIAL, .alignment = 0.5F, .affinity = -0.8F, .generation = 1U}},
        .domain = 0.03F, .clustering = 0.4F, .count = 5U, .confluent = 1U, .seed = 29U},
    .minerals = {GARNET(0.085F, 0.02F, 0.018F), MICA(0.018F, 0.016F, 0.015F), ORTHOCLASE(0.52F, 0.36F, 0.27F, 0.60F, 0.47F, 0.38F), PLAGIOCLASE(0.50F, 0.48F, 0.44F, 0.40F, 0.38F, 0.34F), QUARTZ(0.30F, 0.29F, 0.28F, 0.25F)},
    FOLIATED(1.2F, 0.012F, 2.2F, 1.4F, 1.2F, 8U),
    POLISHED,
    .banding = 1.2F,
};

PRESET material_crystalline material_crystalline_pegmatite = {
    .growth = {.phases = {{.share = 0.04F, .size = 0.012F, .spread = 0.7F, FLAKE, .affinity = 0.8F},
                   {.share = 0.40F, .size = 0.07F, .spread = 0.5F, PHENOCRYST, .affinity = -0.3F, .generation = 1U},
                   {.share = 0.22F, .size = 0.018F, .spread = 0.6F, TABULAR, .generation = 2U},
                   {.share = 0.34F, .size = 0.022F, .spread = 0.6F, INTERSTITIAL, .affinity = 0.4F, .generation = 2U}},
        .domain = 0.12F, .clustering = 0.6F, .count = 4U, .confluent = 1U, .seed = 31U},
    .minerals = {MICA(0.030F, 0.026F, 0.020F), ORTHOCLASE(0.56F, 0.34F, 0.23F, 0.62F, 0.46F, 0.36F), PLAGIOCLASE(0.68F, 0.66F, 0.61F, 0.60F, 0.58F, 0.52F), QUARTZ(0.20F, 0.19F, 0.185F, 0.3F)},
    POLISHED,
};

PRESET material_crystalline material_crystalline_quartzite = {
    .growth = {.phases = {{.share = 0.015F, .size = 0.0003F, .spread = 0.5F, FLAKE, .alignment = 0.8F, .affinity = 1.6F},
                   {.share = 0.80F, .size = 0.0009F, .spread = 0.45F, INTERSTITIAL, .alignment = 0.6F, .affinity = -0.1F, .generation = 1U},
                   {.share = 0.185F, .size = 0.0009F, .spread = 0.45F, INTERSTITIAL, .alignment = 0.6F, .affinity = 1.0F, .generation = 1U}},
        .domain = 0.05F, .clustering = 0.4F, .count = 3U, .confluent = 1U, .seed = 37U},
    .minerals = {MICA(0.16F, 0.14F, 0.11F), QUARTZ(0.58F, 0.56F, 0.53F, 0.08F), QUARTZ(0.42F, 0.33F, 0.25F, 0.12F)},
    FOLIATED(0.9F, 0.008F, 1.6F, 1.4F, 0.9F, 10U),
    POLISHED,
    .banding = 1.0F,
};

PRESET material_crystalline material_crystalline_engineered_quartz = {
    .growth = {.phases = {{.share = 0.22F, .size = 0.0028F, .spread = 0.45F, SHARD},
                   {.share = 0.28F, .size = 0.0012F, .spread = 0.4F, SHARD, .generation = 1U},
                   {.share = 0.02F, .size = 0.0009F, .spread = 0.4F, SHARD, .generation = 1U},
                   {.share = 0.48F, .size = 0.0001F, .spread = 0.3F, INTERSTITIAL, .generation = 2U}},
        .count = 4U, .confluent = 1U, .seed = 41U},
    .minerals = {QUARTZ(0.46F, 0.45F, 0.43F, 0.2F), QUARTZ(0.60F, 0.59F, 0.57F, 0.12F), PYROXENE(0.03F, 0.03F, 0.03F), GROUNDMASS(0.70F, 0.69F, 0.66F)},
    POLISHED,
};

#undef ROUNDED
#undef INTERSTITIAL
#undef TABULAR
#undef PHENOCRYST
#undef LATH
#undef FLAKE
#undef SHARD
#undef MICA
#undef PYROXENE
#undef QUARTZ
#undef PLAGIOCLASE
#undef ORTHOCLASE
#undef LARVIKITE
#undef ORE
#undef GARNET
#undef GROUNDMASS
#undef POLISHED
#undef FOLIATED

#ifdef __METAL_VERSION__

struct Parting {
    float opened;
    float turn;
};

struct Rock_section {
    metal_surface_properties surface;
    Stone_grain grain;
    Dual<2> buried;
    uint phase;
    uint key;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto mirrored_slope(const float slope, const float ior) -> float {
    const float sine = metal::min(1.0F, 2.0F * ior * slope / (1.0F + slope * slope));
    return sine / (1.0F + metal::sqrt(1.0F - sine * sine));
}

static inline auto parted(const material_crystal_planes planes, const Crystallite crystal, const float3 axis, const Dual<3> mottle, const Surface_location at) -> Parting {
    constexpr float variation = 0.8F;
    const float opening = 0.5F * planes.width;
    const float mean = metal::min(safe_div(opening, planes.pitch), 0.5F);
    const auto split = [&] {
        const Lamella leaf = crystal.lamella(axis, planes.pitch, variation, mottle * planes.bend, at);
        const float opened = (coverage(leaf.contact - opening) - coverage(leaf.contact + opening)).value * metal::saturate(0.5F + 2.0F * mottle.value);
        return Parting{metal::mix(mean, opened, leaf.resolved), leaf.resolved * planes.turn * (float(leaf.index & 1) - 0.5F)};
    };
    return planes.pitch > 0.0F && crystal.population == 1.0F ? split() : Parting{mean, 0.0F};
}

static inline auto sectioned(const material_rock_mineral mineral, const Crystallite crystal, const Surface_location at, const metal_surface_properties blank) -> Rock_section {
    constexpr float tone_exponent = 0.6F;
    constexpr uint tone_octaves = 4U;
    const float pixel = at.footprint();
    const bool distinct = crystal.population == 1.0F;
    const float2 cores = 0.5F + (crystal.draw.zw - 0.5F) * metal::rsqrt(crystal.population);
    const material_crystal_grain grain = mineral.grain;
    const float3 stretch(1.0F / grain.length, 1.0F, 1.0F);
    const Wander cloud = grain.pitch > 0.0F && distinct ? wander<tone_octaves>(crystal.local * stretch, grain.pitch, tone_exponent, 1.0F, pixel, crystal.key) : Wander{float4(0.0F), metal::matrix<float, 3, 4>(0.0F)};
    const Dual<3> mottle(cloud.shift.x, crystal.frame * (stretch * float3(cloud.rate[0].x, cloud.rate[1].x, cloud.rate[2].x)));
    const float band = metal::max(metal::max(pixel * metal::length(mottle.slope), grain.width), FLT_MIN);
    const float strung = metal::mix(grain.width, metal::smoothstep(-0.5F, 0.5F, (0.5F * grain.width - metal::abs(mottle.value)) / band), distinct ? noise_visibility(pixel / metal::max(grain.pitch, FLT_MIN)) : 0.0F);
    const Parting broad = parted(mineral.cleavage, crystal, float3(0.0F, 0.0F, 1.0F), mottle, at);
    const Parting cross = parted(mineral.crossing, crystal, float3(0.0F, 1.0F, 0.0F), mottle, at);
    const float inside = 1.0F - metal::min(safe_div(mineral.rim_width, -crystal.edge.value, 1.0F), 1.0F);
    const float rim = mineral.rim_width <= 0.0F ? 0.0F : distinct ? coverage(-along(crystal.edge, at) - mineral.rim_width).value : 1.0F - inside * inside;

    const float4 tones = 1.0F + float4(mineral.cleavage.tone * broad.opened, mineral.crossing.tone * cross.opened, grain.strings * strung, mineral.rim * rim);
    const float tone = exponential_draw(mineral.color.a * metal::rsqrt(crystal.population), crystal.draw.x) * metal::exp(grain.mottle * mottle.value) * tones.x * tones.y * tones.z * tones.w;
    const float inward = 1.0F - metal::saturate(crystal.arrival.value * crystal.arrival.value);
    const auto zoned = [&](const float4 outer, const float4 inner, const float drawn_weight) { return metal::mix(outer.rgb, inner.rgb, metal::saturate(2.0F * drawn_weight * inner.a) * inward); };
    const float3 body = metal::saturate(zoned(mineral.color, mineral.core, cores.x) * tone);

    auto rock = blank;
    rock.base = float4(body, 1.0F);
    rock.subsurface = float4(body, mineral.radius.a);
    rock.subsurface_radius = float4(mineral.radius.rgb, 0.0F);
    rock.ior = mineral.ior;
    rock.roughness = mineral.gloss;

    const float3 pole = crystal.frame[2];
    const float rise = metal::dot(pole, safe_normalize(metal::cross(at.dx, at.dy)));
    const Dual<2> breaking = along(crystal.along_axis(float3(0.0F, 0.0F, 1.0F)) * (-1.0F / metal::copysign(metal::max(metal::abs(rise), FLT_EPSILON), rise)), at);
    const Stone_grain cut{mineral.softness, along(crystal.edge, at), distinct ? breaking : Dual<2>(0.0F)};

    const auto lustrous = [&] {
        const float escape = mineral.ior - metal::sqrt(mineral.ior * mineral.ior - 1.0F) + mineral.luster_roughness * mineral.luster_roughness;
        const Facet planes = crystal.facet(metal::normalize(float3(broad.turn, cross.turn, 1.0F)), escape, at);
        const float steep = metal::length(planes.plane.slope) / metal::length(at.dx);
        const float returned = mineral.luster.a * planes.seen * metal::saturate(1.0F + 2.0F * grain.mottle * mottle.value) * (1.0F - metal::max(broad.opened, cross.opened)) * (1.0F - rim);
        const float3 luster = zoned(mineral.luster, mineral.luster_core, cores.y);
        auto inner = rock;
        inner.coat = float4(1.0F);
        inner.coat_ior = mineral.ior;
        inner.coat_roughness = mineral.gloss;
        inner.coat_darkening = 0.0F;
        inner.specular.a = 0.0F;
        inner.conductor = float4(luster, returned);
        inner.edge = luster;
        inner.roughness = mineral.luster_roughness;
        return Rock_section{inner, cut, returned > 0.0F ? planes.plane * safe_div(mirrored_slope(steep, mineral.ior), steep, mineral.ior) : Dual<2>(0.0F), crystal.phase, crystal.key};
    };
    return mineral.luster.a > 0.0F ? lustrous() : Rock_section{rock, cut, 0.0F, crystal.phase, crystal.key};
}

inline auto material_crystalline::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.stock;
    const auto banded = [&] {
        const Layer lamina = layering(at).lamina;
        return Crystal_setting{lamina.normal, Dual<3>(banding * metal::log(metal::max(lamina.grade.x, FLT_EPSILON))), fabric_pole(layering.inclination, layering.azimuth)};
    };
    const Rock_section bare{held.surface, {0.0F, -INFINITY, 0.0F}, 0.0F, held.constituent, 0U};
    const Rock_section rock = grown<3>(growth, at, banding > 0.0F ? banded() : fabric_setting(growth), bare, [&](const Rock_section before, const Crystallite crystal, const Dual<2> share) {
        const Rock_section next = sectioned(minerals[crystal.phase], crystal, at, held.surface);
        const Rock_section most = share.value > 0.5F ? next : before;
        return share.value < 1.0F ? Rock_section{phase_mixed(before.surface, next.surface, share.value), most.grain, mix(before.buried, next.buried, share.value), most.phase, most.key} : next;
    });
    const Surface_state faced = finish.dressed(held.with<&Surface_state::surface, &Surface_state::constituent>(rock.surface, rock.phase), rock.grain);
    return faced.with<&Surface_state::height, &Surface_state::element>(faced.height + rock.buried, held.element ^ rock.key);
}

#endif
