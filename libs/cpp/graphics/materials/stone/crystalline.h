#pragma once

#include "../structure/crystals.h"
#include "../structure/layering.h"
#include "finish.h"
#include "../../shading/primitives.h"
#include "../stage.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_crystal_grain {
    float mottle PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Spread of tone inside a crystal") USUAL(0.0F, 0.6F);
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between tones across the crystal, 0 for a crystal of one tone");
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Specks at 0, soft clouds at 1");
    float length PARAMETER(parameter_unit_one, 1.0F, 50.0F, "Distance between tones along the crystal over that across it");
    float strings PARAMETER(parameter_unit_one, -1.0F, 4.0F, "Change of tone on strings of a second phase unmixed inside the crystal");
    float width PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the crystal those strings take");
} material_crystal_grain;

typedef struct material_crystal_planes {
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between the planes, 0 for none");
    float variation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of that distance over its mean, 0 for planes in rank");
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of an opened plane");
    float tone PARAMETER(parameter_unit_one, -1.0F, 4.0F, "Change of tone on an opened plane, darker below 0 and lighter above");
    float bend PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Wander of a plane over the distance between them, 0 for the flat planes of a cleavage");
    float turn PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Turn of the lattice from one side of a plane to the other");
} material_crystal_planes;

typedef struct material_crystal_tint {
    packed_float3 rim COLOR("Color where the crystal stopped growing, linear Rec.709");
    packed_float3 core COLOR("Color at its nucleus");
    float zoning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean weight of the core, each crystal zoning outward from it by its own amount");
} material_crystal_tint;

typedef struct material_rock_mineral {
    material_crystal_tint body MEANING("Color of the crystal");
    float spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Spread of tone between crystals") USUAL(0.0F, 0.5F);
    packed_float3 free_path PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Mean free path per channel");
    float scattering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light that scatters inside");
    material_crystal_tint luster MEANING("Color of light returned by planes inside the crystal");
    float glance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light those planes return when they face it");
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

typedef struct material_rock_phase {
    material_crystal_phase habit MEANING("How its crystals grow");
    material_rock_mineral mineral MEANING("What they are made of");
} material_rock_phase;

typedef struct ROLE(substance, 0.3F) material_crystalline {
    material_rock_phase phases[material_crystal_phases];
    material_crystals growth;
    material_layering layering;
    material_variation foliation MEANING("Change of the enrichment from layer to layer");
    material_stone_finish finish;
    float banding PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Weight of the layers in the enrichment that draws minerals together, 0 for a rock without layers");
    STAGE
} material_crystalline;

// --- [PRESETS] -------------------------------------------------------------------------

#define ROUNDED .nucleation = 0.6F, .width = 0.95F, .thickness = 0.85F, .faceting = 0.1F, .raggedness = 0.15F
#define INTERSTITIAL .nucleation = 0.7F, .width = 0.9F, .thickness = 0.8F, .faceting = 0.2F, .raggedness = 0.3F
#define TABULAR .nucleation = 0.6F, .width = 0.65F, .thickness = 0.5F, .faceting = 0.7F, .raggedness = 0.25F
#define PHENOCRYST .nucleation = 0.4F, .width = 0.6F, .thickness = 0.45F, .faceting = 0.9F, .raggedness = 0.1F
#define LATH .nucleation = 0.6F, .width = 0.35F, .thickness = 0.2F, .faceting = 0.9F, .raggedness = 0.15F
#define FLAKE .nucleation = 0.4F, .width = 0.8F, .thickness = 0.35F, .faceting = 0.5F, .raggedness = 0.4F
#define SHARD .nucleation = 0.2F, .width = 0.8F, .thickness = 0.6F, .faceting = 1.0F, .raggedness = 0.12F

#define MICA(red, green, blue) \
    {.body = {.rim = {red, green, blue}}, .spread = 0.35F, .free_path = {5.0e-5F, 5.0e-5F, 5.0e-5F}, .luster = {.rim = {0.35F, 0.3F, 0.24F}}, .glance = 0.3F, .grain = {.mottle = 0.35F, .pitch = 0.0005F, .hurst = 0.6F, .length = 3.0F}, .cleavage = {.pitch = 0.0004F, .variation = 0.8F, .width = 3.0e-5F, .tone = 1.2F}, .luster_roughness = 0.25F, .ior = 1.6F, .gloss = 0.16F, .softness = 1.0F}
#define PYROXENE(red, green, blue) \
    {.body = {.rim = {red, green, blue}}, .spread = 0.35F, .free_path = {5.0e-5F, 5.0e-5F, 5.0e-5F}, .luster = {.rim = {0.3F, 0.28F, 0.25F}}, .glance = 0.08F, .grain = {.mottle = 0.25F, .pitch = 0.0005F, .hurst = 0.6F, .length = 2.0F}, .cleavage = {.pitch = 0.0005F, .variation = 0.8F, .width = 2.0e-5F, .tone = 0.5F}, .luster_roughness = 0.25F, .ior = 1.69F, .gloss = 0.06F, .softness = 0.4F}
#define QUARTZ(red, green, blue, variety) \
    {.body = {.rim = {red, green, blue}, .core = {1.45F * red, 1.45F * green, 1.45F * blue}, .zoning = 0.4F}, .spread = variety, .free_path = {0.005F, 0.005F, 0.0047F}, .scattering = 0.5F, .grain = {.mottle = 0.45F, .pitch = 0.0022F, .hurst = 0.6F, .length = 1.0F}, .cleavage = {.pitch = 0.0016F, .variation = 0.8F, .width = 5.0e-5F, .tone = 1.3F, .bend = 0.55F}, .crossing = {.pitch = 0.0021F, .variation = 0.8F, .width = 4.0e-5F, .tone = 1.1F, .bend = 0.55F}, .ior = 1.544F, .gloss = 0.03F, .rim = 0.35F, .rim_width = 8.0e-5F}
#define PLAGIOCLASE(red, green, blue, inner_red, inner_green, inner_blue) \
    {.body = {.rim = {red, green, blue}, .core = {inner_red, inner_green, inner_blue}, .zoning = 0.6F}, .spread = 0.14F, .free_path = {9.0e-4F, 8.0e-4F, 7.0e-4F}, .scattering = 0.5F, .luster = {.rim = {0.8F, 0.8F, 0.78F}}, .glance = 0.1F, .grain = {.mottle = 0.35F, .pitch = 0.0009F, .hurst = 0.6F, .length = 1.5F, .strings = -0.18F, .width = 0.12F}, .cleavage = {.pitch = 0.0012F, .variation = 0.8F, .width = 5.0e-5F, .tone = -0.15F}, .crossing = {.pitch = 0.0004F, .variation = 0.8F, .turn = 0.12F}, .luster_roughness = 0.25F, .ior = 1.54F, .gloss = 0.05F, .softness = 0.15F, .rim = -0.18F, .rim_width = 8.0e-5F}
#define ORTHOCLASE(red, green, blue, inner_red, inner_green, inner_blue) \
    {.body = {.rim = {red, green, blue}, .core = {inner_red, inner_green, inner_blue}, .zoning = 0.4F}, .spread = 0.16F, .free_path = {0.0011F, 8.0e-4F, 6.0e-4F}, .scattering = 0.5F, .luster = {.rim = {0.8F, 0.75F, 0.7F}}, .glance = 0.1F, .grain = {.mottle = 0.45F, .pitch = 0.0012F, .hurst = 0.6F, .length = 6.0F, .strings = 0.25F, .width = 0.25F}, .cleavage = {.pitch = 0.0011F, .variation = 0.8F, .width = 5.0e-5F, .tone = 0.4F, .bend = 0.1F}, .crossing = {.pitch = 0.008F, .variation = 0.8F, .width = 1.0e-4F, .tone = 0.8F, .bend = 0.3F, .turn = 0.2F}, .luster_roughness = 0.25F, .ior = 1.522F, .gloss = 0.05F, .softness = 0.15F, .rim = -0.18F, .rim_width = 8.0e-5F}
#define LARVIKITE(red, green, blue, bright, flash_red, flash_green, flash_blue, flash) \
    {.body = {.rim = {red, green, blue}, .core = {bright * red, bright * green, bright * blue}, .zoning = 0.4F}, .spread = 0.28F, .free_path = {0.0012F, 0.0012F, 0.0014F}, .scattering = 0.4F, .luster = {.rim = {flash_red, flash_green, flash_blue}, .core = {0.72F, 0.84F, 0.86F}, .zoning = 0.6F}, .glance = flash, .grain = {.mottle = 0.9F, .pitch = 0.0013F, .hurst = 0.6F, .length = 7.0F, .strings = -0.4F, .width = 0.22F}, .cleavage = {.pitch = 0.0008F, .variation = 0.8F, .width = 1.0e-4F, .tone = -0.55F, .bend = 0.15F}, .crossing = {.pitch = 0.006F, .variation = 0.8F, .turn = 0.1F}, .luster_roughness = 0.38F, .ior = 1.53F, .gloss = 0.05F, .softness = 0.15F, .rim = -0.45F, .rim_width = 1.2e-4F}
#define ORE {.body = {.rim = {0.022F, 0.022F, 0.024F}}, .spread = 0.2F, .free_path = {2.0e-5F, 2.0e-5F, 2.0e-5F}, .luster = {.rim = {0.45F, 0.44F, 0.42F}}, .glance = 0.5F, .luster_roughness = 0.2F, .ior = 2.4F, .gloss = 0.06F}
#define GARNET(red, green, blue) {.body = {.rim = {red, green, blue}}, .spread = 0.35F, .free_path = {4.0e-4F, 1.0e-4F, 1.0e-4F}, .scattering = 0.4F, .grain = {.mottle = 0.6F, .pitch = 0.0009F, .hurst = 0.6F, .length = 1.0F, .strings = -0.6F, .width = 0.12F}, .ior = 1.8F, .gloss = 0.05F, .rim = -0.5F, .rim_width = 2.5e-4F}
#define GROUNDMASS(red, green, blue) {.body = {.rim = {red, green, blue}}, .spread = 0.35F, .free_path = {1.5e-4F, 6.0e-5F, 6.0e-5F}, .scattering = 0.3F, .ior = 1.56F, .gloss = 0.05F, .softness = 0.1F}

#define POLISHED .finish = {.roughness = 0.03F, .swell_pitch = 0.02F, .easing = 0.0002F, .chip = 1.5e-4F, .chipping = 0.12F}
#define FOLIATED(contrast_, thickness_, folding, lean, trend, block) \
    .layering = {.folds = {{.amplitude = 0.012F * folding, .wavelength = 0.11F, .hinge = 0.35F, .persistence = 0.08F, .vergence = 0.8F, .roughness = 0.45F, .octaves = 3U}, {.amplitude = 0.05F * folding, .wavelength = 0.55F, .hinge = 1.2F, .persistence = 0.5F, .bearing = 0.4F, .vergence = 0.6F, .roughness = 0.4F, .octaves = 2U}}, \
        .beds = {.thickness = 1.0F, .extent = 1.0F}, \
        .laminae = {.thickness = thickness_, .variation = 1.0F, .correlation = 0.3F, .extent = 24.0F, .pinching = 1.0F, .gradation = 0.35F, .doublings = 6U, .seed = 1U}, \
        .inclination = lean, .azimuth = trend, .seed = block}, .foliation = {.contrast = contrast_, .coherence = 0.3F}

PRESET material_crystalline material_crystalline_bianco_sardo = {
    .phases = {{.habit = {.share = 0.09F, .size = 0.0006F, .spread = 0.75F, FLAKE, .affinity = 2.0F}, .mineral = MICA(0.012F, 0.013F, 0.013F)},
        {.habit = {.share = 0.32F, .size = 0.0027F, .spread = 0.6F, TABULAR, .affinity = -0.3F, .generation = 1U}, .mineral = PLAGIOCLASE(0.60F, 0.585F, 0.605F, 0.49F, 0.48F, 0.48F)},
        {.habit = {.share = 0.23F, .size = 0.0054F, .spread = 0.55F, TABULAR, .affinity = -0.3F, .generation = 1U}, .mineral = ORTHOCLASE(0.52F, 0.49F, 0.43F, 0.57F, 0.55F, 0.51F)},
        {.habit = {.share = 0.35F, .size = 0.0031F, .spread = 0.55F, INTERSTITIAL, .affinity = 0.7F, .generation = 1U}, .mineral = QUARTZ(0.20F, 0.19F, 0.19F, 0.38F)}},
    .growth = {.domain = 0.007F, .clustering = 0.7F, .merging = 1.5e-4F, .confluent = 1U, .seed = 11U},
    POLISHED,
};

PRESET material_crystalline material_crystalline_rosa_porrino = {
    .phases = {{.habit = {.share = 0.055F, .size = 0.0014F, .spread = 0.7F, FLAKE, .affinity = 1.6F}, .mineral = MICA(0.012F, 0.012F, 0.012F)},
        {.habit = {.share = 0.24F, .size = 0.015F, .spread = 0.45F, PHENOCRYST, .affinity = -0.3F, .generation = 1U}, .mineral = ORTHOCLASE(0.62F, 0.44F, 0.36F, 0.50F, 0.28F, 0.205F)},
        {.habit = {.share = 0.18F, .size = 0.0036F, .spread = 0.55F, TABULAR, .affinity = -0.2F, .generation = 2U}, .mineral = PLAGIOCLASE(0.63F, 0.575F, 0.49F, 0.46F, 0.44F, 0.33F)},
        {.habit = {.share = 0.17F, .size = 0.0056F, .spread = 0.5F, TABULAR, .affinity = -0.4F, .generation = 2U}, .mineral = ORTHOCLASE(0.59F, 0.41F, 0.33F, 0.48F, 0.265F, 0.195F)},
        {.habit = {.share = 0.355F, .size = 0.0052F, .spread = 0.5F, INTERSTITIAL, .affinity = 0.7F, .generation = 2U}, .mineral = QUARTZ(0.14F, 0.13F, 0.13F, 0.4F)}},
    .growth = {.domain = 0.013F, .clustering = 0.7F, .merging = 3.0e-4F, .confluent = 1U, .seed = 5U},
    POLISHED,
};

PRESET material_crystalline material_crystalline_baltic_brown = {
    .phases = {{.habit = {.share = 0.08F, .size = 0.0006F, .spread = 0.7F, FLAKE, .affinity = 1.4F}, .mineral = MICA(0.016F, 0.012F, 0.009F)},
        {.habit = {.share = 0.50F, .size = 0.026F, .spread = 0.3F, .nucleation = 0.4F, .width = 0.95F, .thickness = 0.88F, .faceting = 0.05F, .raggedness = 0.08F, .affinity = -0.2F, .mantle = 0.1F, .overgrowth = 2U, .generation = 1U}, .mineral = ORTHOCLASE(0.24F, 0.14F, 0.06F, 0.44F, 0.29F, 0.135F)},
        {.habit = {.share = 0.07F, .size = 0.0018F, .spread = 0.6F, TABULAR, .generation = 2U}, .mineral = PLAGIOCLASE(0.36F, 0.34F, 0.255F, 0.31F, 0.28F, 0.195F)},
        {.habit = {.share = 0.12F, .size = 0.0017F, .spread = 0.7F, TABULAR, .affinity = -1.0F, .generation = 2U}, .mineral = ORTHOCLASE(0.23F, 0.135F, 0.06F, 0.42F, 0.28F, 0.13F)},
        {.habit = {.share = 0.11F, .size = 0.0030F, .spread = 0.5F, ROUNDED, .affinity = 0.6F, .generation = 2U}, .mineral = QUARTZ(0.024F, 0.015F, 0.012F, 0.5F)},
        {.habit = {.share = 0.12F, .size = 0.0012F, .spread = 0.7F, FLAKE, .affinity = 1.2F, .generation = 2U}, .mineral = MICA(0.010F, 0.010F, 0.008F)}},
    .growth = {.domain = 0.009F, .clustering = 0.8F, .merging = 1.2e-4F, .confluent = 1U, .seed = 3U},
    POLISHED,
};

PRESET material_crystalline material_crystalline_blue_pearl = {
    .phases = {{.habit = {.share = 0.03F, .size = 0.001F, .spread = 0.8F, SHARD, .affinity = 1.2F}, .mineral = ORE},
        {.habit = {.share = 0.05F, .size = 0.0022F, .spread = 0.8F, .nucleation = 0.7F, .width = 0.7F, .thickness = 0.45F, .faceting = 0.6F, .raggedness = 0.7F, .affinity = 1.2F}, .mineral = PYROXENE(0.006F, 0.006F, 0.007F)},
        {.habit = {.share = 0.72F, .size = 0.02F, .spread = 0.4F, TABULAR, .alignment = 0.75F, .affinity = 0.2F, .generation = 1U}, .mineral = LARVIKITE(0.017F, 0.026F, 0.027F, 1.6F, 0.08F, 0.24F, 0.68F, 0.95F)},
        {.habit = {.share = 0.15F, .size = 0.009F, .spread = 0.6F, TABULAR, .alignment = 0.7F, .affinity = 0.2F, .generation = 1U}, .mineral = LARVIKITE(0.024F, 0.033F, 0.036F, 1.8F, 0.18F, 0.38F, 0.74F, 0.9F)},
        {.habit = {.share = 0.05F, .size = 0.004F, .spread = 0.6F, TABULAR, .alignment = 0.3F, .affinity = -0.6F, .generation = 1U}, .mineral = LARVIKITE(0.032F, 0.025F, 0.021F, 1.6F, 0.42F, 0.34F, 0.26F, 0.35F)}},
    .growth = {.domain = 0.04F, .clustering = 0.7F, .swing = 1.4F, .merging = 1.0e-4F, .confluent = 1U, .seed = 7U},
    POLISHED,
};

PRESET material_crystalline material_crystalline_kashmir_white = {
    .phases = {{.habit = {.share = 0.02F, .size = 0.0022F, .spread = 0.7F, .nucleation = 0.8F, .width = 0.85F, .thickness = 0.7F, .faceting = 0.5F, .raggedness = 0.9F, .affinity = 2.2F, .mantle = 0.12F, .overgrowth = 1U}, .mineral = GARNET(0.115F, 0.022F, 0.024F)},
        {.habit = {.share = 0.025F, .size = 0.0005F, .spread = 0.7F, FLAKE, .alignment = 0.85F, .affinity = 2.4F}, .mineral = MICA(0.055F, 0.06F, 0.066F)},
        {.habit = {.share = 0.42F, .size = 0.0014F, .spread = 0.6F, TABULAR, .alignment = 0.4F, .affinity = -0.3F, .generation = 1U}, .mineral = ORTHOCLASE(0.66F, 0.65F, 0.62F, 0.52F, 0.505F, 0.46F)},
        {.habit = {.share = 0.25F, .size = 0.0014F, .spread = 0.6F, TABULAR, .affinity = -0.3F, .generation = 1U}, .mineral = PLAGIOCLASE(0.71F, 0.7F, 0.67F, 0.61F, 0.595F, 0.55F)},
        {.habit = {.share = 0.285F, .size = 0.0014F, .spread = 0.6F, INTERSTITIAL, .alignment = 0.7F, .affinity = 0.6F, .generation = 1U}, .mineral = QUARTZ(0.55F, 0.54F, 0.52F, 0.08F)}},
    .growth = {.domain = 0.005F, .clustering = 0.9F, .merging = 2.5e-4F, .confluent = 1U, .seed = 9U},
    FOLIATED(0.7F, 0.003F, 0.35F, 1.5F, 1.5708F, 6U),
    POLISHED,
    .banding = 0.8F,
};

PRESET material_crystalline material_crystalline_absolute_black = {
    .phases = {{.habit = {.share = 0.05F, .size = 0.00035F, .spread = 0.4F, ROUNDED}, .mineral = ORE},
        {.habit = {.share = 0.50F, .size = 0.001F, .spread = 0.45F, LATH, .generation = 1U}, .mineral = PLAGIOCLASE(0.0125F, 0.013F, 0.0135F, 0.022F, 0.023F, 0.024F)},
        {.habit = {.share = 0.45F, .size = 0.001F, .spread = 0.35F, INTERSTITIAL, .generation = 2U}, .mineral = PYROXENE(0.0055F, 0.0058F, 0.006F)}},
    .growth = {.confluent = 1U, .seed = 13U},
    POLISHED,
};

PRESET material_crystalline material_crystalline_black_galaxy = {
    .phases = {{.habit = {.share = 0.02F, .size = 0.0011F, .spread = 0.75F, FLAKE}, .mineral = {.body = {.rim = {0.10F, 0.055F, 0.02F}}, .spread = 0.4F, .free_path = {1.0e-4F, 8.0e-5F, 5.0e-5F}, .luster = {.rim = {0.85F, 0.62F, 0.30F}}, .glance = 0.85F, .grain = {.mottle = 0.6F, .pitch = 0.0004F, .hurst = 0.6F, .length = 5.0F}, .cleavage = {.pitch = 0.00025F, .variation = 0.8F, .width = 3.0e-5F, .tone = -0.4F}, .luster_roughness = 0.3F, .ior = 1.68F, .gloss = 0.05F, .softness = 0.4F}},
        {.habit = {.share = 0.03F, .size = 0.0004F, .spread = 0.4F, ROUNDED}, .mineral = ORE},
        {.habit = {.share = 0.55F, .size = 0.0017F, .spread = 0.45F, LATH, .generation = 1U}, .mineral = PLAGIOCLASE(0.0115F, 0.011F, 0.0105F, 0.021F, 0.020F, 0.019F)},
        {.habit = {.share = 0.40F, .size = 0.0015F, .spread = 0.4F, INTERSTITIAL, .generation = 2U}, .mineral = PYROXENE(0.005F, 0.0048F, 0.0045F)}},
    .growth = {.confluent = 1U, .seed = 17U},
    POLISHED,
};

PRESET material_crystalline material_crystalline_imperial_porphyry = {
    .phases = {{.habit = {.share = 0.03F, .size = 0.001F, .spread = 0.5F, LATH}, .mineral = PYROXENE(0.012F, 0.010F, 0.010F)},
        {.habit = {.share = 0.22F, .size = 0.0021F, .spread = 0.8F, PHENOCRYST, .generation = 1U}, .mineral = PLAGIOCLASE(0.56F, 0.40F, 0.35F, 0.46F, 0.28F, 0.24F)},
        {.habit = {.share = 0.75F, .size = 0.00022F, .spread = 0.35F, INTERSTITIAL, .generation = 2U}, .mineral = GROUNDMASS(0.100F, 0.022F, 0.024F)}},
    .growth = {.confluent = 1U, .seed = 19U},
    POLISHED,
};

PRESET material_crystalline material_crystalline_quartz_porphyry = {
    .phases = {{.habit = {.share = 0.05F, .size = 0.0014F, .spread = 0.5F, FLAKE}, .mineral = MICA(0.012F, 0.010F, 0.009F)},
        {.habit = {.share = 0.16F, .size = 0.0065F, .spread = 0.6F, PHENOCRYST, .generation = 1U}, .mineral = ORTHOCLASE(0.46F, 0.16F, 0.075F, 0.52F, 0.24F, 0.13F)},
        {.habit = {.share = 0.07F, .size = 0.0034F, .spread = 0.5F, PHENOCRYST, .generation = 1U}, .mineral = PLAGIOCLASE(0.40F, 0.36F, 0.24F, 0.34F, 0.28F, 0.17F)},
        {.habit = {.share = 0.10F, .size = 0.0028F, .spread = 0.5F, ROUNDED, .generation = 1U}, .mineral = QUARTZ(0.055F, 0.045F, 0.042F, 0.4F)},
        {.habit = {.share = 0.62F, .size = 0.00025F, .spread = 0.35F, INTERSTITIAL, .generation = 2U}, .mineral = GROUNDMASS(0.125F, 0.066F, 0.046F)}},
    .growth = {.confluent = 1U, .seed = 21U},
    POLISHED,
};

PRESET material_crystalline material_crystalline_charcoal_gneiss = {
    .phases = {{.habit = {.share = 0.03F, .size = 0.0013F, .spread = 0.5F, ROUNDED, .affinity = 0.6F}, .mineral = GARNET(0.055F, 0.018F, 0.017F)},
        {.habit = {.share = 0.27F, .size = 0.001F, .spread = 0.45F, FLAKE, .alignment = 0.9F, .affinity = 1.5F, .generation = 1U}, .mineral = MICA(0.014F, 0.012F, 0.012F)},
        {.habit = {.share = 0.22F, .size = 0.0012F, .spread = 0.35F, TABULAR, .alignment = 0.5F, .affinity = -0.2F, .generation = 1U}, .mineral = ORTHOCLASE(0.080F, 0.052F, 0.050F, 0.12F, 0.085F, 0.082F)},
        {.habit = {.share = 0.24F, .size = 0.0014F, .spread = 0.35F, TABULAR, .alignment = 0.6F, .affinity = -1.0F, .generation = 1U}, .mineral = PLAGIOCLASE(0.12F, 0.132F, 0.155F, 0.18F, 0.19F, 0.21F)},
        {.habit = {.share = 0.24F, .size = 0.0014F, .spread = 0.35F, INTERSTITIAL, .alignment = 0.8F, .affinity = -0.6F, .generation = 1U}, .mineral = QUARTZ(0.072F, 0.077F, 0.088F, 0.2F)}},
    .growth = {.domain = 0.02F, .clustering = 0.3F, .confluent = 1U, .seed = 23U},
    FOLIATED(0.95F, 0.0035F, 1.0F, 1.45F, 1.32F, 6U),
    POLISHED,
    .banding = 1.0F,
};

PRESET material_crystalline material_crystalline_migmatite = {
    .phases = {{.habit = {.share = 0.03F, .size = 0.003F, .spread = 0.5F, ROUNDED, .affinity = 0.8F}, .mineral = GARNET(0.085F, 0.02F, 0.018F)},
        {.habit = {.share = 0.24F, .size = 0.0013F, .spread = 0.5F, FLAKE, .alignment = 0.85F, .affinity = 2.4F, .generation = 1U}, .mineral = MICA(0.018F, 0.016F, 0.015F)},
        {.habit = {.share = 0.30F, .size = 0.0045F, .spread = 0.6F, TABULAR, .alignment = 0.2F, .affinity = -1.2F, .generation = 1U}, .mineral = ORTHOCLASE(0.52F, 0.36F, 0.27F, 0.60F, 0.47F, 0.38F)},
        {.habit = {.share = 0.20F, .size = 0.0025F, .spread = 0.5F, TABULAR, .alignment = 0.4F, .affinity = -0.4F, .generation = 1U}, .mineral = PLAGIOCLASE(0.50F, 0.48F, 0.44F, 0.40F, 0.38F, 0.34F)},
        {.habit = {.share = 0.23F, .size = 0.003F, .spread = 0.5F, INTERSTITIAL, .alignment = 0.5F, .affinity = -0.8F, .generation = 1U}, .mineral = QUARTZ(0.30F, 0.29F, 0.28F, 0.25F)}},
    .growth = {.domain = 0.03F, .clustering = 0.4F, .confluent = 1U, .seed = 29U},
    FOLIATED(1.2F, 0.012F, 2.2F, 1.4F, 1.2F, 8U),
    POLISHED,
    .banding = 1.2F,
};

PRESET material_crystalline material_crystalline_pegmatite = {
    .phases = {{.habit = {.share = 0.04F, .size = 0.012F, .spread = 0.7F, FLAKE, .affinity = 0.8F}, .mineral = MICA(0.030F, 0.026F, 0.020F)},
        {.habit = {.share = 0.40F, .size = 0.07F, .spread = 0.5F, PHENOCRYST, .affinity = -0.3F, .generation = 1U}, .mineral = ORTHOCLASE(0.56F, 0.34F, 0.23F, 0.62F, 0.46F, 0.36F)},
        {.habit = {.share = 0.22F, .size = 0.018F, .spread = 0.6F, TABULAR, .generation = 2U}, .mineral = PLAGIOCLASE(0.68F, 0.66F, 0.61F, 0.60F, 0.58F, 0.52F)},
        {.habit = {.share = 0.34F, .size = 0.022F, .spread = 0.6F, INTERSTITIAL, .affinity = 0.4F, .generation = 2U}, .mineral = QUARTZ(0.20F, 0.19F, 0.185F, 0.3F)}},
    .growth = {.domain = 0.12F, .clustering = 0.6F, .confluent = 1U, .seed = 31U},
    POLISHED,
};

PRESET material_crystalline material_crystalline_quartzite = {
    .phases = {{.habit = {.share = 0.015F, .size = 0.0003F, .spread = 0.5F, FLAKE, .alignment = 0.8F, .affinity = 1.6F}, .mineral = MICA(0.16F, 0.14F, 0.11F)},
        {.habit = {.share = 0.80F, .size = 0.0009F, .spread = 0.45F, INTERSTITIAL, .alignment = 0.6F, .affinity = -0.1F, .generation = 1U}, .mineral = QUARTZ(0.58F, 0.56F, 0.53F, 0.08F)},
        {.habit = {.share = 0.185F, .size = 0.0009F, .spread = 0.45F, INTERSTITIAL, .alignment = 0.6F, .affinity = 1.0F, .generation = 1U}, .mineral = QUARTZ(0.42F, 0.33F, 0.25F, 0.12F)}},
    .growth = {.domain = 0.05F, .clustering = 0.4F, .confluent = 1U, .seed = 37U},
    FOLIATED(0.9F, 0.008F, 1.6F, 1.4F, 0.9F, 10U),
    POLISHED,
    .banding = 1.0F,
};

PRESET material_crystalline material_crystalline_engineered_quartz = {
    .phases = {{.habit = {.share = 0.22F, .size = 0.0028F, .spread = 0.45F, SHARD}, .mineral = QUARTZ(0.46F, 0.45F, 0.43F, 0.2F)},
        {.habit = {.share = 0.28F, .size = 0.0012F, .spread = 0.4F, SHARD, .generation = 1U}, .mineral = QUARTZ(0.60F, 0.59F, 0.57F, 0.12F)},
        {.habit = {.share = 0.02F, .size = 0.0009F, .spread = 0.4F, SHARD, .generation = 1U}, .mineral = PYROXENE(0.03F, 0.03F, 0.03F)},
        {.habit = {.share = 0.48F, .size = 0.0001F, .spread = 0.3F, INTERSTITIAL, .generation = 2U}, .mineral = GROUNDMASS(0.70F, 0.69F, 0.66F)}},
    .growth = {.confluent = 1U, .seed = 41U},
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

static inline auto parted(const material_crystal_planes planes, const Crystallite crystal, const float3 axis, const Dual<3> mottle, const Surface_location at) -> Parting {
    const float opening = 0.5F * planes.width;
    const float mean = metal::min(safe_div(opening, planes.pitch), 0.5F);
    const auto split = [&] {
        const Lamella leaf = crystal.lamella(axis, planes.pitch, planes.variation, mottle * planes.bend, at);
        const float opened = (coverage(leaf.contact - opening) - coverage(leaf.contact + opening)).value * metal::saturate(0.5F + 2.0F * mottle.value);
        return Parting{metal::mix(mean, opened, leaf.resolved), leaf.resolved * planes.turn * (float(leaf.index & 1) - 0.5F)};
    };
    return planes.pitch > 0.0F && crystal.population == 1.0F ? split() : Parting{mean, 0.0F};
}

static inline auto sectioned(const material_rock_mineral mineral, const Crystallite crystal, const Surface_location at, const metal_surface_properties blank) -> Rock_section {
    constexpr uint tone_octaves = 4U;
    const float pixel = at.footprint();
    const bool distinct = crystal.population == 1.0F;
    const float2 cores = 0.5F + (crystal.draw.zw - 0.5F) * metal::rsqrt(crystal.population);
    const material_crystal_grain grain = mineral.grain;
    const float3 stretch(safe_div(1.0F, grain.length), 1.0F, 1.0F);
    const Wander cloud = grain.pitch > 0.0F && distinct ? wander<tone_octaves>(crystal.local * stretch, grain.pitch, grain.hurst, 1.0F, pixel, crystal.key) : Wander{float4(0.0F), metal::matrix<float, 3, 4>(0.0F)};
    const Dual<3> mottle(cloud.shift.x, crystal.frame * (stretch * float3(cloud.rate[0].x, cloud.rate[1].x, cloud.rate[2].x)));
    const float band = metal::max(metal::max(pixel * metal::length(mottle.slope), grain.width), FLT_MIN);
    const float strung = metal::mix(grain.width, metal::smoothstep(-0.5F, 0.5F, (0.5F * grain.width - metal::abs(mottle.value)) / band), distinct ? noise_visibility(pixel / metal::max(grain.pitch, FLT_MIN)) : 0.0F);
    const Parting broad = parted(mineral.cleavage, crystal, float3(0.0F, 0.0F, 1.0F), mottle, at);
    const Parting cross = parted(mineral.crossing, crystal, float3(0.0F, 1.0F, 0.0F), mottle, at);
    const float inside = 1.0F - metal::min(safe_div(mineral.rim_width, -crystal.edge.value, 1.0F), 1.0F);
    const float rim = mineral.rim_width <= 0.0F ? 0.0F : distinct ? coverage(-along(crystal.edge, at) - mineral.rim_width).value : 1.0F - inside * inside;

    const float4 tones = 1.0F + float4(mineral.cleavage.tone * broad.opened, mineral.crossing.tone * cross.opened, grain.strings * strung, mineral.rim * rim);
    const float tone = exponential_draw(mineral.spread * metal::rsqrt(crystal.population), crystal.draw.x) * metal::exp(grain.mottle * mottle.value) * tones.x * tones.y * tones.z * tones.w;
    const float inward = 1.0F - metal::saturate(crystal.arrival.value * crystal.arrival.value);
    const auto zoned = [&](const material_crystal_tint tint, const float weight) { return metal::mix(float3(tint.rim), float3(tint.core), metal::saturate(2.0F * weight * tint.zoning) * inward); };
    const float3 body = metal::saturate(zoned(mineral.body, cores.x) * tone);
    const float ior = metal::max(mineral.ior, 1.0F);

    const auto rock = with<&metal_surface_properties::base, &metal_surface_properties::subsurface, &metal_surface_properties::subsurface_radius, &metal_surface_properties::ior, &metal_surface_properties::roughness>(
        blank, float4(body, 1.0F), float4(body, mineral.scattering), float4(mineral.free_path, 0.0F), ior, mineral.gloss);

    const float3 pole = crystal.frame[2];
    const float rise = metal::dot(pole, safe_normalize(metal::cross(at.dx, at.dy)));
    const Dual<2> breaking = along(crystal.along_axis(float3(0.0F, 0.0F, 1.0F)) * (-1.0F / metal::copysign(metal::max(metal::abs(rise), FLT_EPSILON), rise)), at);
    const Stone_grain cut{.softness = mineral.softness, .edge = along(crystal.edge, at), .plane = distinct ? breaking : Dual<2>(0.0F)};

    const Rock_section plain{.surface = rock, .grain = cut, .buried = 0.0F, .phase = crystal.phase, .key = crystal.key};
    const auto lustrous = [&] {
        const float escape = ior - metal::sqrt(ior * ior - 1.0F) + mineral.luster_roughness * mineral.luster_roughness;
        const Facet planes = crystal.facet(metal::normalize(float3(broad.turn, cross.turn, 1.0F)), escape, at);
        const float steep = metal::length(planes.plane.slope) / metal::length(at.dx);
        const float sine = metal::min(1.0F, 2.0F * ior * steep / (1.0F + steep * steep));
        const float mirrored = safe_div(sine / (1.0F + metal::sqrt(1.0F - sine * sine)), steep, ior);
        const float returned = mineral.glance * planes.seen * metal::saturate(1.0F + 2.0F * grain.mottle * mottle.value) * (1.0F - metal::max(broad.opened, cross.opened)) * (1.0F - rim);
        const float3 luster = zoned(mineral.luster, cores.y);
        const auto inner = with<&metal_surface_properties::coat, &metal_surface_properties::coat_ior, &metal_surface_properties::coat_roughness, &metal_surface_properties::coat_darkening, &metal_surface_properties::specular, &metal_surface_properties::conductor, &metal_surface_properties::edge, &metal_surface_properties::roughness>(
            rock, float4(1.0F), ior, mineral.gloss, 0.0F, float4(rock.specular.rgb, 0.0F), float4(luster, returned), luster, mineral.luster_roughness);
        return with<&Rock_section::surface, &Rock_section::buried>(plain, inner, returned > 0.0F ? planes.plane * mirrored : Dual<2>(0.0F));
    };
    return mineral.glance > 0.0F ? lustrous() : plain;
}

inline auto material_crystalline::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.stock;
    const auto banded = [&] {
        const Layer lamina = layering(restored(layering, at), Gradings::of(), Gradings::of(foliation)).lamina;
        return Crystal_setting{lamina.normal, Dual<3>(banding * metal::log(metal::max(lamina.grade.x, FLT_EPSILON))), fabric_pole(layering.inclination, layering.azimuth)};
    };
    const Rock_section bare{.surface = held.surface, .grain = {.softness = 0.0F, .edge = -INFINITY, .plane = 0.0F}, .buried = 0.0F, .phase = held.constituent, .key = 0U};
    const Rock_section rock = grown<3, material_crystal_phases>(growth, [&](const uint index) { return phases[index].habit; }, at, banding > 0.0F ? banded() : fabric_setting(growth), bare, [&](const Rock_section before, const Crystallite crystal, const Dual<2> share) {
        const Rock_section next = sectioned(phases[crystal.phase].mineral, crystal, at, held.surface);
        const Rock_section most = share.value > 0.5F ? next : before;
        return share.value < 1.0F ? with<&Rock_section::surface, &Rock_section::buried>(most, phase_mixed(before.surface, next.surface, share.value), mix(before.buried, next.buried, share.value)) : next;
    });
    const Surface_state faced = finish.dressed(held.with<&Surface_state::surface, &Surface_state::constituent>(rock.surface, rock.phase), rock.grain);
    return faced.with<&Surface_state::height, &Surface_state::element>(faced.height + rock.buried, held.element ^ rock.key);
}

#endif
