#pragma once

#include "granular.h"
#include "../../shading/parameter.h"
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
