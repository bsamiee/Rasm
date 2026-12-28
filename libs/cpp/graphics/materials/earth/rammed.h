#pragma once

#include "graphics/materials/cement/concrete.h"
#include "graphics/materials/ground/granular.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/shading/parameter.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) material_rammed_earth {
    material_bed soil MEANING("Clay, silt and sand packed in a form or compacted under traffic");
    material_stones stones MEANING("Gravel in the mix, its recess the depth washed out at the bottom of a lift");
    material_lifts lifts MEANING("Layers rammed one on the other");
    material_ties ties MEANING("Holes of the rods that held the form");
    material_fractures settlement MEANING("Cracks opened as the earth settled and dried");
    float compaction PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of open pores ramming closes at the bottom of a lift");
    float sorting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the remaining pores closed at the top by the rammer and the gathered fines") USUAL(0.5F, 1.0F);
    float erosion PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Depth washed from uncompacted earth by runoff from tie holes or across the surface") USUAL(0.0F, 0.006F);
    STAGE
} material_rammed_earth;

#ifdef __METAL_VERSION__

#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_rammed_earth::operator()(const Surface_state substrate) const -> Surface_state {
    const Bedding bed_plane{substrate.stock.normal()};
    const auto rammed = [&](const Surface_state wall, const Bedding bedding) {
        const bool layered = lifts.height > 0.0F;
        const Lift lift = layered ? lifts.laid(wall.site) : Lift{};
        const Dual<2> seen = layered ? lift.visibility(wall.site) : Dual<2>();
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
        const Particle_bed ground = soil.formed(wall, stones.aggregate.packing.grading.diameter(), saturate(soil.moisture + run * openness), openness, bedding);
        const Dual<2> washed = openness * stones.exposure.recess + erosion_depth;
        const Surface_state exposed = stones.aggregate.packing.volume > 0.0F ? stones.settled(ground, max(washed, 0.0F), stones.exposure.hold * openness) : ground.surface().raised(-erosion_depth);
        return exposed >> lifts >> ties;
    };
    const auto settled = [&] {
        const Fractured found = fractures(settlement, substrate.stock);
        return fractured(settlement, found, substrate, [&](const Surface_state wall) { return rammed(wall, bed_plane.moved(found)); });
    };
    return settlement.network.aperture > 0.0F && settlement.network.active() ? settled() : rammed(substrate, bed_plane);
}

#endif
