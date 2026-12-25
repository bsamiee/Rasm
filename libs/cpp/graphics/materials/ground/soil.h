#pragma once

#include "granular.h"
#include "../aggregates/minerals.h"
#include "../aggregates/packing.h"
#include "../stage.h"
#include "../structure/fractures.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) material_soil {
    material_bed bed;
    material_stones stones MEANING("Stones and crumbs in the soil");
    material_rind crust MEANING("Thin skin of settled fines, gone in places");
    material_fractures shrinkage MEANING("Cracks through the whole layer as it dried, later ones ending on older ones at right angles, edges curling up");
    material_fractures crazing MEANING("Cracks of a plate's own skin");
    float seating PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Standard deviation of the height and tilt of a plate that came loose") USUAL(0.0F, 0.005F);
    STAGE
} material_soil;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_soil::operator()(const Surface_state held) const -> Surface_state {
    const material_fractures plates = shrinkage;
    const material_fractures skin = crazing;
    const auto formed = [&](const Surface_state ground) { return ground >> bed >> stones >> crust; };
    const auto crazed = [&](const Surface_state ground) { return skin.aperture > 0.0F ? fractured(skin, ground, formed) : formed(ground); };
    const auto dried = [&] {
        return fractured(plates, held, [&](const Surface_state plate) {
            const Surface_state whole = crazed(plate);
            return seating > 0.0F ? whole.raised(undulation(plate.stock, plates.across, plate.element) * seating) : whole;
        });
    };
    return plates.aperture > 0.0F ? dried() : crazed(held);
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

// --- [CRACKS]

PRESET material_fractures material_fractures_hairlines = {.filling = {.body = {.color = {0.2F, 0.12F, 0.065F, 1.0F}, .roughness = 0.96F, .ior = 1.5F, .relief = -0.0014F}, .opacity = 0.7F, .batter = 0.6F}, .walls = {.amplitude = 0.006F, .reach = 0.05F, .hurst = 0.75F, .ductility = 0.25F}, .across = 0.08F, .along = 0.08F, .turn = 0.9F, .spread = 0.9F, .bend = 0.4F, .share = 0.8F, .aperture = 0.0009F, .aperture_spread = 0.6F, .scaling = 0.7F, .sheets = 2U, .ratio = 0.6F, .taper = 0.6F, .segment = 0.05F, .branches = 1U, .branch_angle = 0.8F, .branch_length = 0.4F, .seed = 3U};

// --- [DRIED]

PRESET material_soil material_soil_dried_mud = {
    .bed = {.body = {.color = {0.68F, 0.44F, 0.25F, 1.0F}, .roughness = 0.94F, .ior = 1.5F}, .swell = {.amplitude = 0.004F, .reach = 0.7F, .hurst = 0.75F, .ductility = 1.0F}, .grain = 0.006F, .relief = 0.0003F, .persistence = 0.6F, .speckle = 0.03F, .mottle = 0.05F, .patch = 0.15F, .porosity = 0.9F, .seed = 1U},
    .shrinkage = {.filling = {.body = {.color = {0.26F, 0.155F, 0.075F, 1.0F}, .roughness = 0.96F, .ior = 1.5F, .relief = -0.018F}, .margin = {.color = {0.52F, 0.31F, 0.13F, 1.0F}, .roughness = 0.96F, .ior = 1.5F, .relief = -0.005F}, .opacity = 1.0F, .margin_width = 0.008F, .margin_spread = 0.7F, .batter = 0.6F},
        .walls = {.amplitude = 0.024F, .reach = 0.3F, .hurst = 0.75F, .ductility = 0.6F}, .across = 0.62F, .along = 0.62F, .turn = 0.3F, .spread = 0.6F, .bend = 0.45F, .share = 1.0F, .aperture = 0.03F, .aperture_spread = 0.25F, .scaling = 0.6F, .divisions = 6U, .division = 0.86F, .rounding = 0.05F, .curl = 0.004F, .curl_reach = 0.022F, .seed = 2U},
    .crazing = material_fractures_hairlines, .seating = 0.003F
};
PRESET material_soil material_soil_playa = {
    .bed = {.body = {.color = {0.255F, 0.185F, 0.135F, 1.0F}, .roughness = 0.94F, .ior = 1.5F}, .swell = {.amplitude = 0.005F, .reach = 0.4F, .hurst = 0.75F, .ductility = 1.0F}, .grain = 0.002F, .relief = 0.0003F, .persistence = 0.65F, .speckle = 0.1F, .mottle = 0.08F, .patch = 0.12F, .porosity = 0.9F, .seed = 4U},
    .stones = {.aggregate = {.packing = {.grading = {.sieves = {{.opening = 0.009F, .passing = 1.0F}, {.opening = 0.005F, .passing = 0.7F}, {.opening = 0.0025F, .passing = 0.45F}, {.opening = 0.0012F, .passing = 0.2F}}, .finest = 0.0006F}, .shape = material_particle_shape_weathered, .volume = 0.05F, .film = 0.0001F, .patch = 0.3F, .segregation = 0.4F, .seed = 5U}, .parts = {{.kind = material_particle_kind_basalt, .share = 0.6F}, {.kind = material_particle_kind_ironstone, .share = 0.25F}, {.kind = material_particle_kind_quartz, .share = 0.15F}}}, .exposure = {.cut = 0.002F, .recess = 0.0006F}, .roughness = 0.8F, .dusting = 0.25F},
    .crust = material_rind_silt,
    .shrinkage = {.filling = {.body = {.color = {0.13F, 0.09F, 0.06F, 1.0F}, .roughness = 0.96F, .ior = 1.5F, .relief = -0.009F}, .opacity = 0.9F, .batter = 0.5F}, .walls = {.amplitude = 0.02F, .reach = 0.12F, .hurst = 0.7F, .ductility = 0.3F}, .across = 0.45F, .along = 0.45F, .turn = 0.4F, .spread = 0.7F, .bend = 0.5F, .share = 0.9F, .aperture = 0.005F, .aperture_spread = 0.6F, .scaling = 0.7F, .divisions = 7U, .division = 0.9F, .healing = 0.35F, .rounding = 0.04F, .curl = 0.0008F, .curl_reach = 0.012F, .seed = 7U},
    .seating = 0.0016F
};
PRESET material_soil material_soil_drying_clay = {
    .bed = {.body = {.color = {0.1F, 0.064F, 0.042F, 1.0F}, .roughness = 0.94F, .ior = 1.5F}, .swell = {.amplitude = 0.004F, .reach = 0.35F, .hurst = 0.75F, .ductility = 1.0F}, .grain = 0.004F, .relief = 0.0003F, .persistence = 0.6F, .speckle = 0.06F, .mottle = 0.1F, .patch = 0.2F, .moisture = 0.6F, .porosity = 0.9F, .seed = 8U},
    .crust = {.tint = {4.2F, 4.8F, 5.2F}, .share = 0.05F, .thickness = 0.0012F, .reach = 0.07F, .raggedness = 0.45F, .seed = 9U},
    .shrinkage = {.filling = {.body = {.color = {0.018F, 0.012F, 0.008F, 1.0F}, .roughness = 0.96F, .ior = 1.5F, .relief = -0.01F}, .opacity = 1.0F, .batter = 0.4F}, .walls = {.amplitude = 0.018F, .reach = 0.16F, .hurst = 0.7F, .ductility = 0.35F}, .across = 0.5F, .along = 0.5F, .turn = 0.35F, .spread = 0.6F, .bend = 0.4F, .share = 1.0F, .aperture = 0.006F, .aperture_spread = 0.4F, .scaling = 0.8F, .divisions = 7U, .division = 0.9F, .healing = 0.25F, .rounding = 0.05F, .curl = 0.0028F, .curl_reach = 0.012F, .seed = 10U},
    .crazing = material_fractures_hairlines, .seating = 0.0012F
};

// --- [LOOSE]

PRESET material_soil material_soil_laterite = {
    .bed = {.body = {.color = {0.2F, 0.088F, 0.048F, 1.0F}, .roughness = 0.94F, .ior = 1.5F}, .swell = {.amplitude = 0.022F, .reach = 0.6F, .hurst = 0.75F, .ductility = 1.0F}, .grain = 0.012F, .relief = 0.0016F, .persistence = 0.62F, .speckle = 0.08F, .mottle = 0.1F, .patch = 0.4F, .porosity = 0.9F, .seed = 12U},
    .stones = {.aggregate = {.packing = {.grading = {.sieves = {{.opening = 0.045F, .passing = 1.0F}, {.opening = 0.02F, .passing = 0.7F}, {.opening = 0.009F, .passing = 0.42F}, {.opening = 0.004F, .passing = 0.2F}}, .finest = 0.002F}, .shape = material_particle_shape_weathered, .volume = 0.36F, .film = 0.0002F, .alignment = 0.3F, .patch = 0.5F, .segregation = 0.7F, .seed = 13U}, .parts = {{.kind = {.body = {.color = {0.21F, 0.09F, 0.05F, 1.0F}, .roughness = 0.94F, .ior = 1.5F}, .variety = 0.16F, .stretch = 1.0F}, .share = 0.86F}, {.kind = material_particle_kind_ironstone, .share = 0.08F}, {.kind = material_particle_kind_quartz, .share = 0.06F, .fining = 0.25F}}},
        .exposure = {.recess = 0.009F, .fillet = 0.0015F}, .face = {.amplitude = 0.0012F, .reach = 0.015F, .hurst = 0.7F, .ductility = 0.6F}, .roughness = 0.92F, .dusting = 0.35F}
};
PRESET material_soil material_soil_loose_earth = {
    .bed = {.body = {.color = {0.13F, 0.078F, 0.04F, 1.0F}, .roughness = 0.94F, .ior = 1.5F}, .swell = {.amplitude = 0.012F, .reach = 0.4F, .hurst = 0.75F, .ductility = 1.0F}, .grain = 0.014F, .relief = 0.0024F, .persistence = 0.68F, .speckle = 0.14F, .mottle = 0.08F, .patch = 0.3F, .porosity = 0.95F, .seed = 14U},
    .stones = {.aggregate = {.packing = {.grading = {.sieves = {{.opening = 0.016F, .passing = 1.0F}, {.opening = 0.008F, .passing = 0.8F}, {.opening = 0.004F, .passing = 0.5F}, {.opening = 0.002F, .passing = 0.25F}}, .finest = 0.001F}, .shape = material_particle_shape_weathered, .volume = 0.5F, .film = 0.0001F, .patch = 0.2F, .segregation = 0.4F, .seed = 15U}, .parts = {{.kind = {.body = {.color = {0.115F, 0.07F, 0.036F, 1.0F}, .roughness = 0.94F, .ior = 1.5F}, .variety = 0.16F, .stretch = 1.0F}, .share = 0.6F}, {.kind = {.body = {.color = {0.2F, 0.125F, 0.06F, 1.0F}, .roughness = 0.94F, .ior = 1.5F}, .variety = 0.16F, .stretch = 1.0F}, .share = 0.24F}, {.kind = material_particle_kind_basalt, .share = 0.1F}, {.kind = material_particle_kind_sandstone, .share = 0.06F}}},
        .exposure = {.recess = 0.005F, .fillet = 0.0006F}, .face = {.amplitude = 0.0007F, .reach = 0.006F, .hurst = 0.6F, .ductility = 0.5F}, .roughness = 0.94F, .dusting = 0.2F}
};
PRESET material_soil material_soil_trodden_clay = {
    .bed = {.body = {.color = {0.4F, 0.32F, 0.17F, 1.0F}, .roughness = 0.94F, .ior = 1.5F}, .swell = {.amplitude = 0.02F, .reach = 0.4F, .hurst = 0.75F, .ductility = 1.0F}, .treads = {.width = 0.11F, .size = 0.3F, .pitch = 0.016F, .tread = 0.0025F, .spacing = 0.5F, .share = 0.75F, .depth = 0.022F, .rim = 0.005F, .steepness = 1.1F, .crumbling = 0.006F, .disorder = 3.1416F, .seed = 16U}, .grain = 0.02F, .relief = 0.0022F, .persistence = 0.6F, .speckle = 0.05F, .mottle = 0.12F, .patch = 0.25F, .porosity = 0.9F, .seed = 17U},
    .stones = {.aggregate = {.packing = {.grading = {.sieves = {{.opening = 0.035F, .passing = 1.0F}, {.opening = 0.016F, .passing = 0.75F}, {.opening = 0.007F, .passing = 0.45F}, {.opening = 0.003F, .passing = 0.2F}}, .finest = 0.0015F}, .shape = material_particle_shape_weathered, .volume = 0.16F, .film = 0.0002F, .patch = 0.25F, .segregation = 0.9F, .seed = 18U}, .parts = {{.kind = {.body = {.color = {0.4F, 0.32F, 0.17F, 1.0F}, .roughness = 0.94F, .ior = 1.5F}, .variety = 0.16F, .stretch = 1.0F}, .share = 0.94F}, {.kind = material_particle_kind_basalt, .share = 0.06F}}},
        .exposure = {.recess = 0.006F, .fillet = 0.001F}, .face = {.amplitude = 0.0015F, .reach = 0.012F, .hurst = 0.7F, .ductility = 0.35F}, .roughness = 0.94F, .dusting = 0.3F},
    .crazing = material_fractures_hairlines
};

