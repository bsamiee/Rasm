#pragma once

#include "../coatings/paint.h"
#include "../weathering/leaks.h"
#include "alloys.h"
#include "corrosion.h"
#include "../../shading/primitives.h"
#include "../stage.h"
#include "../weathering/fronts.h"
#include "finishes.h"
#include "treated.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.2F) material_painted_metal {
    material_metal metal;
    material_paint paint MEANING("Coats over it, sound where no front arrived");
    material_corrosion corrosion MEANING("What the bared metal does, its sites and age replaced by those below");
    material_leaks leaks MEANING("Runs over sound paint, their sites and age replaced by those below");
    material_fronts failure MEANING("Places the coats fail at, one center for pit, bared metal, primer, rim and run, the dose being years");
    float age PARAMETER(parameter_unit_year, 0.0F, 200.0F, "Time since it was painted, 0 for sound paint");
    float primer PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that age the primer has been failing for") USUAL(0.7F, 1.0F);
    float bare PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that age the metal has been corroding for") USUAL(0.5F, 1.0F);
    uint32_t reserved;
    STAGE
} material_painted_metal;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_painted_metal::operator()(const Surface_state held) const -> Surface_state {
    const auto failing = [&](const material_coating coat, const float dose) { return with<&material_coating::loss>(coat, with<&material_loss::fronts, &material_loss::dose>(coat.loss, failure, dose)); };
    const auto coats = with<&material_paint::primer, &material_paint::color>(paint, failing(paint.primer, age * primer), failing(paint.color, age));
    const auto rusting = with<&material_corrosion::system, &material_corrosion::age>(corrosion, with<&material_corrosion_system::attack>(corrosion.system, failure), age * bare);
    const auto running = with<&material_leaks::sources, &material_leaks::age>(leaks, failure, age * bare);
    const Surface_state attacked = held >> metal;
    return running.over(coats.over(held, [&](const Surface_state at) { return at >> metal >> rusting; }, attacked), attacked);
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

#if __STDC_HOSTED__ || defined(__METAL_VERSION__)

PRESET material_painted_metal material_painted_metal_peeling_steel = {.metal = {.alloy = material_alloy_carbon_steel, .finish = material_finish_rolled},
    .paint = {.primer = material_coating_red_oxide, .color = material_coating_enamel},
    .corrosion = {.system = material_corrosion_system_steel, .climate = material_climate_urban},
    .leaks = material_leaks_rust,
    .failure = {.preference = {.edge = 1.0F, .seam = 2.0F, .runoff = 1.0F, .reach = 0.01F, .clustering = 1.0F, .cluster = 0.3F}, .sites = {.spacing = 0.2F, .delay = 12.0F, .speed = 0.003F, .speed_spread = 1.5F, .raggedness = 0.35F, .generations = 5U}, .seed = 61U},
    .age = 8.0F, .primer = 0.9F, .bare = 0.75F};
PRESET material_painted_metal material_painted_metal_chipped_enamel = {.metal = {.alloy = material_alloy_carbon_steel, .finish = material_finish_rolled},
    .paint = {.primer = material_coating_ground_enamel, .color = material_coating_white_enamel},
    .corrosion = {.system = material_corrosion_system_steel, .climate = material_climate_indoor},
    .leaks = material_leaks_rust,
    .failure = {.preference = {.edge = 3.0F, .seam = 2.0F, .reach = 0.006F, .clustering = 1.0F, .cluster = 0.4F}, .sites = {.spacing = 0.25F, .delay = 60.0F, .speed = 0.0012F, .speed_spread = 1.5F, .raggedness = 0.5F, .generations = 4U}, .grain = 0.012F, .seed = 67U},
    .age = 12.0F, .primer = 0.75F, .bare = 0.6F};
PRESET material_painted_metal material_painted_metal_distressed_black = {.metal = {.alloy = material_alloy_carbon_steel, .finish = material_finish_rolled},
    .paint = {.primer = {.film = {.colorants = {{pigment_iron_oxide_red, 0.25F}, {pigment_titanium_white, 0.03F}}, .thickness = 0.00004F, .leveling = 0.001F, .cling = 0.4F, .roughness = 0.65F, .ior = 1.5F}, .seed = 71U},
        .color = {.film = {.colorants = {{pigment_ivory_black, 0.12F}, {pigment_titanium_white, 0.004F}}, .thickness = 0.00006F, .leveling = 0.0012F, .cling = 0.3F, .unevenness = 0.15F, .reach = 0.3F, .roughness = 0.4F, .ior = 1.5F, .chalking = 0.05F}, .strokes = material_strokes_spray, .seed = 72U}},
    .corrosion = {.system = material_corrosion_system_steel, .climate = material_climate_indoor},
    .failure = {.preference = {.edge = 4.0F, .seam = 3.0F, .reach = 0.004F, .clustering = 1.6F, .cluster = 0.25F}, .sites = {.spacing = 0.03F, .delay = 90.0F, .speed = 0.0003F, .speed_spread = 2.0F, .raggedness = 0.6F, .generations = 5U}, .grain = 0.01F, .seed = 73U},
    .age = 10.0F, .primer = 0.6F, .bare = 0.4F};

#endif
