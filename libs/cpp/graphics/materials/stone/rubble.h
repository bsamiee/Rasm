#pragma once

#include "../ground/granular.h"
#include "../layouts/joints.h"
#include "../layouts/units.h"
#include "../aggregates/packing.h"
#include "../stage.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 2.0F) material_rubble {
    material_units units;
    material_granular stone MEANING("Rock the units were broken from: its groundmass with the split face as swell, and mineral grains the face cuts through");
    material_rind rind MEANING("Weathered skin of a stone, spalled off in places");
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of tone between stones") USUAL(0.05F, 0.35F);
    material_pointing pointing MEANING("Mortar between the stones and how a hand left it");
    STAGE
} material_rubble;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_rubble::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state block = held >> units;
    const float tone = lognormal(variety, normal_quantile(unit_draws(pcg(uint4(block.element, rind.seed, 1U, 0U))).x));
    const Surface_state split = block >> stone >> rind;
    const Surface_state faced =
        split.with<&Surface_state::surface, &Surface_state::element, &Surface_state::edge, &Surface_state::constituent>(retoned(split.surface, tone), block.element, block.edge, 0U);
    return faced >> pointing;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_rubble material_rubble_sandstone = {
    .units = {.size = {0.474F, 0.314F}, .joint = {0.026F, 0.026F}, .depth = 0.05F, .scatter = {0.24F, 0.22F}, .cut = {4.0F, 4.0F, 4.0F},
        .tolerance = {.shift = {0.004F, 0.004F}, .size = {0.006F, 0.006F}, .tilt = {0.03F, 0.03F}, .turn = 0.02F, .thickness = 0.006F, .wander = 0.0045F, .reach = 0.14F, .raggedness = 0.55F, .drift = 0.006F, .span = 1.2F},
        .edge = {.breaks = {.share = 0.35F, .size = 0.06F, .slope = 0.3F, .jag = 0.25F, .raggedness = 0.6F, .halvings = 3U}, .width = 0.018F, .depth = 0.009F, .fullness = 1.8F, .corner = 0.012F}, .turns = 2U, .divisions = 2U, .tessellation = material_tessellation_ashlar, .seed = 1U},
    .stone = {.bed = {.body = {.color = {0.37F, 0.195F, 0.07F}, .roughness = 0.88F, .ior = 1.54F}, .swell = {.amplitude = 0.0085F, .reach = 0.2F, .hurst = 0.8F, .ductility = 0.35F}, .grain = 0.0025F, .relief = 0.0003F, .persistence = 0.65F, .speckle = 0.1F, .mottle = 0.32F, .patch = 0.16F, .porosity = 0.6F, .seed = 2U}},
    .rind = {.tint = {1.32F, 1.75F, 2.9F}, .share = 0.24F, .thickness = 0.0009F, .reach = 0.09F, .raggedness = 0.72F, .seed = 3U}, .variety = 0.24F,
    .pointing = {.mortar = {.color = {0.27F, 0.26F, 0.235F}, .porosity = 0.3F, .sand = {.color = {0.3915F, 0.377F, 0.329F}, .dark = {0.1215F, 0.117F, 0.1057F}, .opacity = 0.75F, .size = 0.0022F, .share = 0.5F, .relief = 0.3F, .raggedness = 0.25F, .roughness = 0.88F, .halvings = 2U}, .relief = 0.0011F, .pitch = 0.03F, .persistence = 0.6F, .mottle = 0.12F, .patch = 0.08F, .marbling = 0.7F, .roughness = 0.9F, .seed = 14U},
        .joint = {.recess = 0.007F, .hollow = -0.003F, .fullness = 2.0F, .shed = 1.5708F, .feather = 1.2F}, .smear = 0.06F, .reach = 0.02F, .raggedness = 0.6F, .seed = 4U}
};
PRESET material_rubble material_rubble_limestone = {
    .units = {.size = {0.22F, 0.066F}, .joint = {0.03F, 0.026F}, .depth = 0.05F, .cell = material_cell_running, .scatter = {0.24F, 0.13F}, .cut = {4.0F, 4.0F, 4.0F},
        .tolerance = {.shift = {0.007F, 0.005F}, .size = {0.016F, 0.009F}, .tilt = {0.05F, 0.055F}, .turn = 0.035F, .thickness = 0.01F, .wander = 0.0055F, .reach = 0.07F, .raggedness = 0.6F, .drift = 0.01F, .span = 0.9F},
        .edge = {.breaks = {.share = 0.6F, .size = 0.06F, .slope = 0.35F, .jag = 0.25F, .raggedness = 0.6F, .halvings = 3U}, .width = 0.02F, .depth = 0.013F, .fullness = 1.6F, .corner = 0.012F}, .turns = 2U, .seed = 5U},
    .stone = {.bed = {.body = {.color = {0.46F, 0.385F, 0.29F}, .roughness = 0.88F, .ior = 1.54F}, .swell = {.amplitude = 0.0095F, .reach = 0.11F, .hurst = 0.8F, .ductility = 0.15F}, .grain = 0.003F, .relief = 0.0002F, .persistence = 0.55F, .speckle = 0.04F, .mottle = 0.1F, .patch = 0.1F, .porosity = 0.4F, .seed = 6U}},
    .rind = {.tint = {0.42F, 0.46F, 0.52F}, .share = 0.26F, .thickness = 0.0005F, .reach = 0.1F, .raggedness = 0.74F, .seed = 7U}, .variety = 0.12F,
    .pointing = {.mortar = {.color = {0.2F, 0.118F, 0.074F}, .porosity = 0.3F, .sand = {.color = {0.29F, 0.1711F, 0.1036F}, .dark = {0.09F, 0.0531F, 0.0333F}, .opacity = 0.75F, .size = 0.0022F, .share = 0.5F, .relief = 0.3F, .raggedness = 0.25F, .roughness = 0.88F, .halvings = 2U}, .relief = 0.0011F, .pitch = 0.03F, .persistence = 0.6F, .mottle = 0.12F, .patch = 0.08F, .marbling = 0.7F, .roughness = 0.9F, .seed = 14U},
        .joint = {.recess = 0.005F, .fullness = 2.0F, .shed = 1.5708F, .feather = 0.55F}, .missing = 0.05F, .cavity = 0.012F, .crumble = 0.08F, .smear = 0.14F, .reach = 0.03F, .raggedness = 0.6F, .seed = 8U}
};
PRESET material_rubble material_rubble_granite = {
    .units = {.size = {0.416F, 0.273F}, .joint = {0.014F, 0.012F}, .depth = 0.05F, .cell = material_cell_rubble, .scatter = {0.16F, 0.12F}, .cut = {4.0F, 4.0F, 4.0F},
        .tolerance = {.shift = {0.003F, 0.003F}, .size = {0.004F, 0.004F}, .tilt = {0.028F, 0.028F}, .turn = 0.008F, .thickness = 0.0075F, .wander = 0.002F, .reach = 0.08F, .raggedness = 0.55F, .drift = 0.006F, .span = 1.5F},
        .edge = {.breaks = {.share = 0.25F, .size = 0.05F, .slope = 0.3F, .jag = 0.25F, .raggedness = 0.6F, .halvings = 2U}, .width = 0.035F, .depth = 0.014F, .fullness = 1.3F, .corner = 0.006F}, .turns = 1U, .seed = 9U},
    .stone = {.bed = {.body = {.color = {0.225F, 0.215F, 0.2F}, .roughness = 0.88F, .ior = 1.54F}, .swell = {.amplitude = 0.0095F, .reach = 0.18F, .hurst = 0.8F, .ductility = 0.1F}, .grain = 0.003F, .relief = 0.00045F, .persistence = 0.6F, .speckle = 0.14F, .mottle = 0.08F, .patch = 0.2F, .porosity = 0.15F, .seed = 10U},
        .stones = {.aggregate = {.packing = {.grading = {.sieves = {{.opening = 0.0065F, .passing = 1.0F}, {.opening = 0.004F, .passing = 0.6F}, {.opening = 0.0025F, .passing = 0.3F}, {.opening = 0.0015F, .passing = 0.1F}}, .finest = 0.001F}, .shape = material_particle_shape_crushed, .volume = 0.6F, .film = 0.00005F, .seed = 11U}, .parts = {{.kind = {.body = {.color = {0.4F, 0.37F, 0.33F}, .roughness = 0.88F, .ior = 1.54F}, .variety = 0.18F, .stretch = 1.0F}, .share = 0.34F, .fining = -0.2F}, {.kind = {.body = {.color = {0.25F, 0.24F, 0.225F}, .roughness = 0.88F, .ior = 1.54F}, .variety = 0.18F, .stretch = 1.0F}, .share = 0.36F}, {.kind = {.body = {.color = {0.035F, 0.034F, 0.034F}, .roughness = 0.88F, .ior = 1.54F}, .variety = 0.18F, .stretch = 1.0F}, .share = 0.3F, .fining = 0.2F}}}, .exposure = {.cut = 0.004F}, .roughness = 0.7F}},
    .rind = {.tint = {1.3F, 0.85F, 0.5F}, .share = 0.07F, .thickness = 0.0002F, .reach = 0.12F, .raggedness = 0.75F, .seed = 12U}, .variety = 0.15F,
    .pointing = {.mortar = {.color = {0.27F, 0.215F, 0.14F}, .porosity = 0.3F, .sand = {.color = {0.3915F, 0.3117F, 0.196F}, .dark = {0.1215F, 0.09675F, 0.063F}, .opacity = 0.75F, .size = 0.0022F, .share = 0.5F, .relief = 0.3F, .raggedness = 0.25F, .roughness = 0.88F, .halvings = 2U}, .relief = 0.0011F, .pitch = 0.03F, .persistence = 0.6F, .mottle = 0.12F, .patch = 0.08F, .marbling = 0.7F, .roughness = 0.9F, .seed = 14U},
        .joint = {.recess = 0.012F, .hollow = 0.002F, .fullness = 2.0F, .shed = 1.5708F, .feather = 1.4F}, .missing = 0.08F, .cavity = 0.01F, .crumble = 0.12F, .raggedness = 0.6F, .seed = 13U}
};

PRESET material_units material_units_paving = {
    .size = {0.463F, 0.368F}, .joint = {0.002F, 0.002F}, .depth = 0.004F, .cell = material_cell_running, .scatter = {0.145F, 0.0F},
    .tolerance = {.shift = {0.0002F, 0.0002F}, .size = {0.0002F, 0.0002F}, .tilt = {0.0008F, 0.0008F}, .turn = 0.0004F, .thickness = 0.0002F},
    .edge = {.breaks = {.share = 0.03F, .size = 0.006F, .slope = 0.4F, .jag = 0.2F, .raggedness = 0.55F, .halvings = 2U}, .width = 0.0012F, .depth = 0.0007F, .fullness = 2.0F},
    .cut = {4.0F, 4.0F, 4.0F}, .turns = 2U, .seed = 17U
};
