#pragma once

#include "../../shading/parameter.h"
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
