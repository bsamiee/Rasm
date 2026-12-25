#pragma once

#include "../ground/granular.h"
#include "../layouts/units.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_rubble {
    material_units units;
    material_granular stone MEANING("Rock the units were broken from: its groundmass with the split face as swell, and mineral grains the face cuts through");
    material_rind rind MEANING("Weathered skin of a stone, spalled off in places");
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of tone between stones") USUAL(0.05F, 0.35F);
    material_granular mortar;
    STAGE
} material_rubble;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_rubble::operator()(const Surface_state held) const -> Surface_state {
    const Laid_unit laid = units.laid(held);
    const Dual<2> level = held.height + laid.joint;
    const auto quarried = [&] {
        const Surface_state block = laid.state;
        const Surface_state split = block >> stone >> rind;
        const float tone = lognormal(variety, normal_quantile(unit_draws(pcg(uint4(block.element, rind.seed, 1U, 0U))).x));
        return split.with<&Surface_state::surface, &Surface_state::element, &Surface_state::edge, &Surface_state::constituent>(retoned(split.surface, tone), block.element, block.edge, 0U);
    };
    const auto pointed = [&] { return laid.bed.with<&Surface_state::constituent>(1U) >> mortar; };
    const float rough = farthest_deviation * (stone.bed.swell.amplitude + stone.bed.relief + mortar.bed.swell.amplitude + mortar.bed.relief);
    const Surface_state wall = laid.state.height.value - level.value > rough ? quarried() : laid.filled(quarried(), pointed());
    return wall.with<&Surface_state::bed>(level);
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

#define ROCK(red, green, blue) {.color = {red, green, blue, 1.0F}, .roughness = 0.88F, .ior = 1.54F}
#define SPLIT(rise, extent, bent) {.amplitude = rise, .reach = extent, .hurst = 0.8F, .ductility = bent}
#define GRAIN(red, green, blue) {.body = ROCK(red, green, blue), .variety = 0.18F}
#define MORTAR(red, green, blue, draw) {.bed = {.body = {.color = {red, green, blue, 1.0F}, .roughness = 0.92F, .ior = 1.5F}, .swell = SPLIT(0.002F, 0.12F, 0.8F), .grain = 0.004F, .relief = 0.0004F, .persistence = 0.65F, .speckle = 0.08F, .mottle = 0.1F, .patch = 0.15F, .porosity = 0.7F, .seed = draw}, .stones = {.aggregate = material_aggregate_sand, .exposure = {.recess = 0.0006F}, .roughness = 0.75F, .dusting = 0.3F}}

PRESET material_rubble material_rubble_sandstone = {
    .units = {.module = {0.5F, 0.34F}, .scatter = {0.24F, 0.22F}, .cut = {4.0F, 4.0F, 4.0F, 0.0F},
        .tolerance = {.shift = {0.004F, 0.004F}, .size = {0.006F, 0.006F}, .tilt = {0.03F, 0.03F}, .turn = 0.02F, .thickness = 0.006F, .wander = 0.0045F, .reach = 0.14F, .raggedness = 0.55F, .drift = 0.006F, .span = 1.2F},
        .edge = {.width = 0.018F, .depth = 0.009F, .fullness = 1.8F, .corner = 0.012F, .breakage = 0.35F, .break_size = 0.03F, .break_slope = 0.3F, .break_jag = 0.25F, .break_raggedness = 0.6F, .break_halvings = 3U},
        .joint = {.width = {0.026F, 0.026F}, .recess = 0.007F, .hollow = -0.003F, .fullness = 2.0F, .shed = 1.5708F, .feather = 1.2F}, .turns = 2U, .divisions = 2U, .tessellation = material_tessellation_ashlar, .seed = 1U},
    .stone = {.bed = {.body = ROCK(0.37F, 0.195F, 0.07F), .swell = SPLIT(0.0085F, 0.2F, 0.35F), .grain = 0.0025F, .relief = 0.0003F, .persistence = 0.65F, .speckle = 0.1F, .mottle = 0.32F, .patch = 0.16F, .porosity = 0.6F, .seed = 2U}},
    .rind = {.tint = {1.32F, 1.75F, 2.9F, 0.24F}, .thickness = 0.0009F, .reach = 0.09F, .raggedness = 0.72F, .seed = 3U}, .variety = 0.24F,
    .mortar = MORTAR(0.27F, 0.26F, 0.235F, 4U)
};
PRESET material_rubble material_rubble_limestone = {
    .units = {.cell = material_cell_running, .module = {0.25F, 0.092F}, .scatter = {0.24F, 0.13F}, .cut = {4.0F, 4.0F, 4.0F, 0.0F},
        .tolerance = {.shift = {0.007F, 0.005F}, .size = {0.016F, 0.009F}, .tilt = {0.05F, 0.055F}, .turn = 0.035F, .thickness = 0.01F, .wander = 0.0055F, .reach = 0.07F, .raggedness = 0.6F, .drift = 0.01F, .span = 0.9F},
        .edge = {.width = 0.02F, .depth = 0.013F, .fullness = 1.6F, .corner = 0.012F, .breakage = 0.6F, .break_size = 0.03F, .break_slope = 0.35F, .break_jag = 0.25F, .break_raggedness = 0.6F, .break_halvings = 3U},
        .joint = {.width = {0.03F, 0.026F}, .recess = 0.005F, .fullness = 2.0F, .shed = 1.5708F, .missing = 0.05F, .cavity = 0.012F, .feather = 0.55F}, .turns = 2U, .seed = 5U},
    .stone = {.bed = {.body = ROCK(0.46F, 0.385F, 0.29F), .swell = SPLIT(0.0095F, 0.11F, 0.15F), .grain = 0.003F, .relief = 0.0002F, .persistence = 0.55F, .speckle = 0.04F, .mottle = 0.1F, .patch = 0.1F, .porosity = 0.4F, .seed = 6U}},
    .rind = {.tint = {0.42F, 0.46F, 0.52F, 0.26F}, .thickness = 0.0005F, .reach = 0.1F, .raggedness = 0.74F, .seed = 7U}, .variety = 0.12F,
    .mortar = MORTAR(0.2F, 0.118F, 0.074F, 8U)
};
PRESET material_rubble material_rubble_granite = {
    .units = {.cell = material_cell_rubble, .module = {0.43F, 0.285F}, .scatter = {0.16F, 0.12F}, .cut = {4.0F, 4.0F, 4.0F, 0.0F},
        .tolerance = {.shift = {0.003F, 0.003F}, .size = {0.004F, 0.004F}, .tilt = {0.028F, 0.028F}, .turn = 0.008F, .thickness = 0.0075F, .wander = 0.002F, .reach = 0.08F, .raggedness = 0.55F, .drift = 0.006F, .span = 1.5F},
        .edge = {.width = 0.035F, .depth = 0.014F, .fullness = 1.3F, .corner = 0.006F, .breakage = 0.25F, .break_size = 0.025F, .break_slope = 0.3F, .break_jag = 0.25F, .break_raggedness = 0.6F, .break_halvings = 2U},
        .joint = {.width = {0.014F, 0.012F}, .recess = 0.012F, .hollow = 0.002F, .fullness = 2.0F, .shed = 1.5708F, .feather = 1.4F}, .turns = 1U, .seed = 9U},
    .stone = {.bed = {.body = ROCK(0.225F, 0.215F, 0.2F), .swell = SPLIT(0.0095F, 0.18F, 0.1F), .grain = 0.003F, .relief = 0.00045F, .persistence = 0.6F, .speckle = 0.14F, .mottle = 0.08F, .patch = 0.2F, .porosity = 0.15F, .seed = 10U},
        .stones = {.aggregate = {.packing = {.grading = {.openings = {0.0065F, 0.004F, 0.0025F, 0.0015F}, .passing = {1.0F, 0.6F, 0.3F, 0.1F}, .finest = 0.001F}, .shape = material_particle_shape_crushed, .volume = 0.6F, .film = 0.00005F, .seed = 11U}, .kinds = {GRAIN(0.4F, 0.37F, 0.33F), GRAIN(0.25F, 0.24F, 0.225F), GRAIN(0.035F, 0.034F, 0.034F)}, .shares = {0.34F, 0.36F, 0.3F}, .fining = {-0.2F, 0.0F, 0.2F}}, .exposure = {.cut = 0.004F}, .roughness = 0.7F}},
    .rind = {.tint = {1.3F, 0.85F, 0.5F, 0.07F}, .thickness = 0.0002F, .reach = 0.12F, .raggedness = 0.75F, .seed = 12U}, .variety = 0.15F,
    .mortar = MORTAR(0.27F, 0.215F, 0.14F, 13U)
};

#undef ROCK
#undef SPLIT
#undef GRAIN
#undef MORTAR
