#pragma once

#include "../../shading/parameter.h"
#include "../ground/granular.h"
#include "../stage.h"
#include "concrete.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) material_rammed_earth {
    material_bed soil MEANING("Clay, silt and sand as the form left them");
    material_stones stones MEANING("Gravel in the mix, its recess the depth washed out at the bottom of a lift");
    material_lifts lifts MEANING("Layers rammed one on the other");
    material_ties ties MEANING("Holes of the rods that held the form");
    material_fractures settlement MEANING("Cracks opened as lifts settled and the wall dried");
    float compaction PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of open pores ramming closes at the bottom of a lift");
    float sorting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the remaining pores closed at the top by the rammer and the gathered fines") USUAL(0.5F, 1.0F);
    float erosion PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Depth washed from uncompacted earth where water runs down from ties or across the wall") USUAL(0.0F, 0.006F);
    STAGE
} material_rammed_earth;

#ifdef __METAL_VERSION__

#include "../../shading/primitives.h"
#include "../structure/fractures.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_rammed_earth::operator()(const Surface_state substrate) const -> Surface_state {
    const auto rammed = [&](const Surface_state wall) {
        const bool layered = lifts.height > 0.0F;
        const Lift lift = layered ? lifts.laid(wall.site) : Lift{};
        const float seen = layered ? lift.visibility(wall.site) : 0.0F;
        const Dual<2> compacted_fraction = compaction + (layered ? mix(Dual<2>(1.0F / 3.0F), squared(lift.fraction()), seen) : Dual<2>()) * (sorting * (1.0F - compaction));
        const Dual<2> openness = 1.0F - compacted_fraction;
        const auto tie_runoff = [&] {
            const Tie_site tie = ties.placed(wall.site);
            const float reach = metal::max(ties.halo, 4.0F * ties.radius);
            const float width = ties.radius + 0.25F * ties.halo;
            const Dual<2> below = max(-tie.above, 0.0F);
            return coverage(tie.above) * exp(-below / reach - squared(tie.across / width));
        };
        const Dual<2> run = erosion > 0.0F && ties.laid() ? tie_runoff() : Dual<2>();
        const Dual<2> erosion_depth = openness * (run + wall.surroundings.washed) * erosion;
        const material_bed compacted = with<&material_bed::porosity, &material_bed::moisture>(soil,
            soil.porosity * openness.value, metal::saturate(soil.moisture + run.value * openness.value));
        const Particle_bed ground = compacted.formed(wall, openness);
        const Dual<2> washed = openness * stones.exposure.recess + erosion_depth;
        const float3 slope = surface_gradient(wall.stock, washed);
        const auto recess = [&](const float3 place) { return max(Dual<3>(washed.value + metal::dot(place - wall.stock.point, slope), slope), 0.0F); };
        const auto exposure = with<&material_exposure::hold>(stones.exposure, stones.exposure.hold * openness.value);
        const auto rubble = with<&material_stones::exposure>(stones, exposure);
        const Surface_state exposed = rubble.aggregate.packing.volume > 0.0F ? rubble.settled(ground, recess) : ground.surface().raised(-erosion_depth);
        return exposed >> lifts >> ties;
    };
    return settlement.aperture > 0.0F && settlement.sized() ? fractured(settlement, substrate, rammed) : rammed(substrate);
}

#endif
