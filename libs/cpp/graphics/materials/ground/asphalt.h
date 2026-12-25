#pragma once

#include "granular.h"
#include "../../shading/primitives.h"
#include "../aggregates/minerals.h"
#include "../aggregates/packing.h"
#include "../stage.h"
#include "../structure/fractures.h"
#include "../structure/relief.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.5F) material_asphalt {
    material_bed mastic MEANING("Bitumen, filler and fine sand between the stones, and the swells the roller left");
    material_stones stones;
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Median thickness of the bitumen over a stone") USUAL(0.000006F, 0.00002F);
    float adhesion PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of that thickness between stones") USUAL(0.2F, 1.0F);
    float stripping PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the stones bitumen never held to") USUAL(0.0F, 0.05F);
    float wear PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth tires took off the highest faces, baring each stone that reached above it") USUAL(0.0F, 0.0005F);
    float tracking PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of that wear between wheel paths and the rest");
    float track PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between places tires wear most") USUAL(0.3F, 2.0F);
    material_fractures cracks;
    uint32_t seed MEANING("Draw of the film");
    STAGE
} material_asphalt;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_asphalt::operator()(const Surface_state held) const -> Surface_state {
    const auto paved = [&](const Surface_state ground) {
        const Surface_state bound = ground >> mastic;
        const Surface_state laid = bound >> stones;
        const float4 draw = unit_draws(pcg(uint4(laid.element, seed, 1U, 0U)));
        const float traffic = wear * uneven(ground.stock.point, track, brownian, tracking, ground.stock.footprint(), branch(seed, 2U));
        const float amplitude = stones.face.amplitude;
        const auto rubbed = [&] {
            const float coated = film * lognormal(adhesion, normal_quantile(draw.x));
            return draw.y < stripping ? Dual<2>(1.0F) : coverage(bound.height - laid.height + (amplitude + coated - traffic));
        };
        const Dual<2> bare = laid.element != ground.element ? rubbed() : Dual<2>(metal::saturate(safe_div(traffic, 2.0F * amplitude)));
        return laid.replaced(bound.surface, 1.0F - bare, laid.constituent).with<&Surface_state::wear>(metal::max(laid.wear, bare.value));
    };
    const material_fractures set = cracks;
    return cracks.aperture > 0.0F ? fractured(set, held, paved) : paved(held);
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_aggregate material_aggregate_roadstone = {
    .packing = {.grading = material_grading_dense_asphalt, .shape = material_particle_shape_crushed, .volume = 0.7F, .film = 0.00012F, .alignment = 0.45F, .patch = 0.25F, .segregation = 0.25F, .seed = 2U},
    .parts = {{.kind = material_particle_kind_granite, .share = 0.46F}, {.kind = material_particle_kind_basalt, .share = 0.34F, .fining = -0.1F}, {.kind = material_particle_kind_limestone, .share = 0.1F, .fining = 0.1F}, {.kind = material_particle_kind_ironstone, .share = 0.05F, .fining = 0.1F}, {.kind = material_particle_kind_quartz, .share = 0.05F, .fining = 0.2F}}
};
PRESET material_fracture_walls material_fracture_walls_crushed_face = {.amplitude = 0.0003F, .reach = 0.005F, .hurst = 0.8F, .ductility = 0.2F};
PRESET material_stones material_stones_worn_road = {.aggregate = material_aggregate_roadstone, .exposure = {.cut = 0.003F, .recess = 0.0013F, .fillet = 0.0004F, .gap = 0.0001F, .hold = 0.16F, .hold_spread = 0.1F, .loosening = 0.1F}, .face = material_fracture_walls_crushed_face, .roughness = 0.5F, .dusting = 0.12F};

PRESET material_asphalt material_asphalt_new = {
    .mastic = {.body = {.color = {0.066F, 0.061F, 0.058F, 1.0F}, .roughness = 0.62F, .ior = 1.58F}, .swell = {.amplitude = 0.0008F, .reach = 0.8F, .hurst = 0.6F, .ductility = 1.0F}, .grain = 0.0016F, .relief = 0.00014F, .persistence = 0.7F, .speckle = 0.16F, .mottle = 0.07F, .patch = 0.4F, .porosity = 0.5F, .seed = 1U},
    .stones = {.aggregate = material_aggregate_roadstone, .exposure = {.cut = 0.004F, .recess = 0.0006F, .fillet = 0.0004F}, .face = material_fracture_walls_crushed_face, .roughness = 0.6F},
    .film = 0.000012F, .adhesion = 0.4F, .stripping = 0.012F, .seed = 3U
};
PRESET material_asphalt material_asphalt_worn = {
    .mastic = {.body = {.color = {0.074F, 0.072F, 0.063F, 1.0F}, .roughness = 0.85F, .ior = 1.58F}, .swell = {.amplitude = 0.003F, .reach = 0.8F, .hurst = 0.6F, .ductility = 1.0F}, .grain = 0.0016F, .relief = 0.00014F, .persistence = 0.7F, .speckle = 0.16F, .mottle = 0.07F, .patch = 0.4F, .porosity = 0.5F, .seed = 1U}, .stones = material_stones_worn_road, .film = 0.000009F, .adhesion = 0.8F, .stripping = 0.03F, .tracking = 0.7F, .track = 0.7F, .wear = 0.00032F, .seed = 4U
};
PRESET material_asphalt material_asphalt_cracked = {
    .mastic = {.body = {.color = {0.08F, 0.057F, 0.043F, 1.0F}, .roughness = 0.88F, .ior = 1.58F}, .swell = {.amplitude = 0.002F, .reach = 0.8F, .hurst = 0.6F, .ductility = 1.0F}, .grain = 0.0016F, .relief = 0.00014F, .persistence = 0.7F, .speckle = 0.16F, .mottle = 0.07F, .patch = 0.4F, .porosity = 0.5F, .seed = 1U}, .stones = material_stones_worn_road, .film = 0.000009F, .adhesion = 0.8F, .stripping = 0.03F, .tracking = 0.7F, .track = 0.7F, .wear = 0.0002F,
    .cracks = {.filling = {.body = {.color = {0.25F, 0.135F, 0.07F, 1.0F}, .roughness = 0.95F, .ior = 1.5F, .relief = -0.0025F}, .margin = {.color = {0.05F, 0.038F, 0.03F, 1.0F}, .roughness = 0.9F, .ior = 1.5F, .relief = -0.0008F}, .opacity = 1.0F, .margin_width = 0.0025F, .margin_spread = 0.8F, .batter = 0.5F},
        .walls = {.amplitude = 0.022F, .reach = 0.3F, .hurst = 0.62F, .ductility = 0.1F}, .across = 0.26F, .along = 1.6F, .attitude = {.strike = 1.5708F}, .turn = 0.12F, .spread = 0.9F, .bend = 0.15F, .share = 0.75F, .aperture = 0.007F, .aperture_spread = 0.5F, .scaling = 0.7F, .zone = 1.2F, .zoning = 0.5F,
        .sheets = 2U, .ratio = 0.55F, .taper = 0.6F, .step = 0.02F, .segment = 0.22F, .branches = 1U, .branch_angle = 0.45F, .branch_length = 0.3F, .seed = 5U},
    .seed = 6U
};
PRESET material_asphalt material_asphalt_chipped = {
    .mastic = {.body = {.color = {0.066F, 0.054F, 0.046F, 1.0F}, .roughness = 0.85F, .ior = 1.58F}, .swell = {.amplitude = 0.0015F, .reach = 0.8F, .hurst = 0.6F, .ductility = 1.0F}, .grain = 0.0016F, .relief = 0.00014F, .persistence = 0.7F, .speckle = 0.16F, .mottle = 0.07F, .patch = 0.4F, .porosity = 0.5F, .seed = 1U},
    .stones = {.aggregate = {.packing = {.grading = {.sieves = {{.opening = 0.02F, .passing = 1.0F}, {.opening = 0.014F, .passing = 0.45F}, {.opening = 0.0024F, .passing = 0.42F}, {.opening = 0.0012F, .passing = 0.2F}}, .finest = 0.0006F}, .shape = material_particle_shape_crushed, .volume = 0.6F, .film = 0.0002F, .alignment = 0.7F, .patch = 0.14F, .segregation = 0.85F, .seed = 7U},
            .parts = {{.kind = {.body = {.color = {0.25F, 0.077F, 0.04F, 1.0F}, .roughness = 0.6F, .ior = 1.55F}, .figure = {.color = {0.34F, 0.15F, 0.095F, 1.0F}, .roughness = 0.6F, .ior = 1.55F}, .variety = 0.24F, .clouding = 0.3F, .veining = 0.02F, .pitch = 0.004F, .stretch = 1.2F}, .share = 0.86F, .fining = -1.2F}, {.kind = material_particle_kind_basalt, .share = 0.1F, .fining = 0.4F}, {.kind = material_particle_kind_granite, .share = 0.04F, .fining = 0.3F}}},
        .exposure = {.cut = 0.004F, .recess = 0.0011F, .fillet = 0.0008F, .hold = 0.12F, .hold_spread = 0.1F}, .face = material_fracture_walls_crushed_face, .roughness = 0.62F, .dusting = 0.08F},
    .film = 0.000009F, .adhesion = 0.8F, .stripping = 0.03F, .tracking = 0.7F, .track = 0.7F, .wear = 0.0005F, .seed = 8U
};
