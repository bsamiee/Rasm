#pragma once

#include "granular.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/shading/parameter.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) material_soil {
    material_bed bed;
    material_stones stones MEANING("Stones and crumbs in the soil");
    material_rind crust MEANING("Thin skin of settled fines, gone in places");
    material_fractures shrinkage MEANING("Cracks through the whole layer as it dried, later ones ending on older ones at right angles, edges curling up");
    material_fractures crazing MEANING("Cracks of a plate's own skin");
    float seating PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Standard deviation of the height and tilt of a plate that came loose") USUAL(0.0F, 0.005F);
    float evaporation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Variation in drying between patches of the bed");
    float capillary PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Standing water depth that rewets the surface, 0 for no rewetting") USUAL(0.001F, 0.02F);
    STAGE
} material_soil;

#ifdef __METAL_VERSION__

#include "graphics/materials/aggregates/packing.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_soil::operator()(const Surface_state substrate) const -> Surface_state {
    const Surface_location at = substrate.stock;
    const auto exposed = [&] { return wander(at.point, bed.patch, brownian, 1.0F, at.footprint(), branch(bed.seed, 5U)).uneven(0, at)(evaporation); };
    const Dual<2> dry = saturate((1.0F - bed.moisture) * (evaporation * bed.patch > 0.0F ? exposed() : Dual<2>(1.0F)));
    const Dual<2> shrinkage_weight = squared(dry);
    const Dual<2> surface_dryness = sqrt(dry);
    const Dual<2> deficit = capillary > 0.0F ? dry * exp(-max(substrate.surroundings.water, 0.0F) / capillary) : dry;
    const auto sample_soil = [&](const Surface_state ground, const Bedding bedding) {
        return crust.settled(stones.over(bed.formed(ground, stones.aggregate.packing.grading.diameter(), 1.0F - deficit, 1.0F, bedding)), surface_dryness);
    };
    const auto sample_surface_crazing = [&](const Surface_state ground, const Bedding bedding) {
        const auto crazed = [&] {
            const auto surface_cracks = with<&material_fractures::network>(crazing, with<&material_fracture_network::seed>(crazing.network, branch(crazing.network.seed, ground.element)));
            const Fractured found = fractures(surface_cracks, ground.stock, surface_dryness);
            return fractured(surface_cracks, found, ground, [&](const Surface_state skin) { return sample_soil(skin, bedding.moved(found)); }, surface_dryness);
        };
        return crazing.network.aperture * surface_dryness.value > 0.0F && crazing.network.active() ? crazed() : sample_soil(ground, bedding);
    };
    const Bedding bed_plane{at.normal()};
    const auto sample_shrinkage_cracks = [&] {
        const Fractured found = fractures(shrinkage, at, shrinkage_weight);
        const auto settled = [&](const Surface_state plate) {
            const Surface_state whole = sample_surface_crazing(plate, bed_plane.moved(found));
            const auto settle_fragment = [&] {
                const float4 lean = signed_draws(pcg(uint4(plate.element, shrinkage.network.seed, 8U, 0U)));
                const float3 tilt = shrinkage.network.attitude() * float3(lean.x / shrinkage.network.across, lean.y / shrinkage.network.along, 0.0F);
                const float seen = noise_visibility(safe_div(at.footprint(), metal::min(shrinkage.network.across, shrinkage.network.along)));
                return whole.raised(Dual<2>(lean.z + metal::dot(at.point - found.center, tilt), at.differential(tilt)) * (seating * shrinkage_weight * seen));
            };
            return seating > 0.0F && shrinkage.network.divides() ? settle_fragment() : whole;
        };
        return fractured(shrinkage, found, substrate, settled, shrinkage_weight);
    };
    return shrinkage.network.aperture * shrinkage_weight.value > 0.0F && shrinkage.network.active() ? sample_shrinkage_cracks() : sample_surface_crazing(substrate, bed_plane);
}

#endif
