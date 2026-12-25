#pragma once

#include "../../shading/parameter.h"
#include "../aggregates/minerals.h"
#include "../aggregates/packing.h"
#include "../ground/granular.h"
#include "../stage.h"
#include "concrete.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) material_rammed_earth {
    material_bed soil MEANING("Clay, silt and sand as the form left them");
    material_stones stones MEANING("Gravel in the mix, its recess the depth washed out at the bottom of a lift");
    material_lifts lifts MEANING("Layers rammed one on the other");
    material_ties ties MEANING("Holes of the rods that held the form");
    float sorting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the washed depth lost toward the top of a lift, where ramming drives the fines up") USUAL(0.5F, 1.0F);
    STAGE
} material_rammed_earth;

#ifdef __METAL_VERSION__

#include "../../shading/primitives.h"
#include "../structure/fractures.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_rammed_earth::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state ground = held >> soil;
    const auto rammed = [&] {
        const Lift lift = lifts.laid(held.site);
        const float whole = metal::max(lift.above.value + lift.below.value, FLT_MIN);
        const float washed = stones.exposure.recess;
        const float3 rise = float3(0.0F, -washed * sorting / whole, 0.0F);
        const auto recess = [&](const float3 place) {
            const float height = (lift.above.value + place.y - held.stock.point.y) / whole;
            return Dual<3>(washed * (1.0F - sorting * metal::saturate(height)), height > 0.0F && height < 1.0F ? rise : float3(0.0F));
        };
        return stones.settled(ground, recess) >> lifts;
    };
    return (lifts.height > 0.0F ? rammed() : ground >> stones) >> ties;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_rammed_earth material_rammed_earth_ochre = {
    .soil = {.body = {.color = {0.42F, 0.265F, 0.145F}, .roughness = 0.94F, .ior = 1.5F}, .swell = {.amplitude = 0.0015F, .reach = 0.5F, .hurst = 0.7F, .ductility = 1.0F}, .grain = 0.004F, .relief = 0.0004F, .persistence = 0.6F, .speckle = 0.14F, .mottle = 0.08F, .patch = 0.25F, .porosity = 0.9F, .seed = 1U},
    .stones = {.aggregate = {.packing = {.grading = {.sieves = {{.opening = 0.016F, .passing = 1.0F}, {.opening = 0.008F, .passing = 0.7F}, {.opening = 0.004F, .passing = 0.45F}, {.opening = 0.002F, .passing = 0.22F}}, .finest = 0.001F}, .shape = material_particle_shape_weathered, .volume = 0.38F, .film = 0.0002F, .patch = 0.25F, .segregation = 0.4F, .seed = 2U},
            .parts = {{.kind = material_particle_kind_sandstone, .share = 0.5F}, {.kind = material_particle_kind_limestone, .share = 0.25F}, {.kind = material_particle_kind_ironstone, .share = 0.15F}, {.kind = material_particle_kind_quartz, .share = 0.1F, .fining = 0.2F}}},
        .exposure = {.recess = 0.0035F, .fillet = 0.0008F, .hold = 0.2F, .hold_spread = 0.12F}, .face = {.amplitude = 0.0004F, .reach = 0.006F, .hurst = 0.7F, .ductility = 0.5F}, .roughness = 0.9F, .dusting = 0.4F},
    .lifts = {.height = 0.125F, .variation = 0.35F, .slump = 0.008F, .reach = 0.35F, .tone = 0.12F, .bleed = 0.14F, .depth = 0.03F, .seam = 0.0012F, .seed = 3U},
    .ties = {.spacing = {1.2F, 0.75F}, .origin = {0.6F, 0.4F}, .radius = 0.013F, .taper = 0.9F, .depth = 0.05F, .tolerance = 0.006F, .breaks = {.share = 0.35F, .size = 0.014F, .slope = 0.4F, .jag = 0.25F, .raggedness = 0.6F, .halvings = 2U}, .seed = 4U},
    .sorting = 0.8F
};
