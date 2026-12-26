#pragma once

#include "../../shading/parameter.h"
#include "../stage.h"
#include "../structure/fractures.h"
#include "granular.h"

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

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_soil::operator()(const Surface_state substrate) const -> Surface_state {
    const Surface_location at = substrate.stock;
    const float moisture_deficit = (1.0F - bed.moisture) * uneven(at.point, bed.patch, brownian, evaporation, at.footprint(), branch(bed.seed, 5U));
    const float dry = metal::saturate(moisture_deficit);
    const float shrinkage_weight = dry * dry;
    const float surface_dryness = metal::sqrt(dry);
    const float wet = capillary > 0.0F ? 1.0F - metal::exp(-max(substrate.surroundings.water, 0.0F).value / capillary) : 0.0F;
    const material_bed mud = with<&material_bed::moisture>(bed, 1.0F - dry * (1.0F - wet));
    const material_rind rind = with<&material_rind::share, &material_rind::thickness>(crust, crust.share * surface_dryness, crust.thickness * surface_dryness);
    const material_fractures plates = with<&material_fractures::aperture, &material_fractures::curl>(shrinkage, shrinkage.aperture * shrinkage_weight, shrinkage.curl * shrinkage_weight);
    const auto sample_soil = [&](const Surface_state ground) { return stones.over(ground, mud) >> rind; };
    const auto sample_surface_crazing = [&](const Surface_state ground) {
        const auto surface_cracks = with<&material_fractures::aperture, &material_fractures::curl, &material_fractures::seed>(
            crazing, crazing.aperture * surface_dryness, crazing.curl * surface_dryness, branch(crazing.seed, ground.element));
        return surface_cracks.aperture > 0.0F && surface_cracks.sized() ? fractured(surface_cracks, ground, sample_soil) : sample_soil(ground);
    };
    const auto sample_shrinkage_cracks = [&] {
        const Fractured found = fractures(plates, at);
        return fractured(plates, found, substrate, [&](const Surface_state plate) {
            const Surface_state whole = sample_surface_crazing(plate);
            const auto settle_fragment = [&] {
                const float4 lean = signed_draws(pcg(uint4(plate.element, plates.seed, 8U, 0U)));
                const float3 tilt = plates.attitude() * float3(lean.x / plates.across, lean.y / plates.along, 0.0F);
                const float seen = noise_visibility(safe_div(at.footprint(), metal::min(plates.across, plates.along)));
                return whole.raised(Dual<2>(lean.z + metal::dot(at.point - found.center, tilt), at.differential(tilt)) * (seating * shrinkage_weight * seen));
            };
            return seating > 0.0F && plates.divides() ? settle_fragment() : whole;
        });
    };
    return plates.aperture > 0.0F && plates.sized() ? sample_shrinkage_cracks() : sample_surface_crazing(substrate);
}

#endif
