#pragma once

#include "graphics/imaging/relief/erosion.h"
#include "graphics/imaging/relief/sky_view.h"
#include "graphics/materials/stage.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 0.3F) material_weathering {
    Relief_sky_view sky MEANING("Horizon of the surface at this point in its history");
    Relief_erosion weather MEANING("Storms of this exposure and how the ground answers them. No storms leave the surface intact");
    float finest PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Finest relief that influences subsequent processes. Three further scales progress by factors of four. Zero keeps the previous scales");
    float burnish PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Erosion depth that polishes a surface by half. Zero leaves its finish intact");
    float run PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance previous deposits can travel before a later stage lays them down. Zero for none") USUAL(0.01F, 0.5F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance over which transported material falls to 1/e") USUAL(0.01F, 0.5F);
    STAGE
} material_weathering;

#ifdef __METAL_VERSION__

#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_weathering::operator()(const Surface_state substrate) const -> Surface_state {
    const float worn = metal::max(substrate.surroundings.worn.value, 0.0F);
    const float polish = burnish > 0.0F ? worn / (worn + burnish) : 0.0F;
    const auto burnished_surface = with<&metal_surface_properties::roughness, &metal_surface_properties::coat_roughness>(
        substrate.surface, substrate.surface.roughness * (1.0F - polish), substrate.surface.coat_roughness * (1.0F - polish));
    return substrate.with<&Surface_state::surface, &Surface_state::coat, &Surface_state::wear>(burnished_surface, substrate.coat + substrate.surroundings.loose, metal::max(substrate.wear, polish));
}

#endif
