#pragma once

#include "../../shading/primitives.h"
#include "../coatings/paint.h"
#include "../stage.h"
#include "../weathering/fronts.h"
#include "../weathering/leaks.h"
#include "alloys.h"
#include "corrosion.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.2F) material_painted_metal {
    material_metal metal;
    material_paint paint MEANING("Coats over it, sound where no front arrived");
    material_corrosion corrosion MEANING("Corrosion of the ground before painting and at places opened by a later failure");
    material_leaks leaks MEANING("Material deposited by water from old sources and from newly opened coating failures");
    material_fronts failure MEANING("Points and cuts where the coats fail, exposing primer and metal and feeding runoff as they grow, the dose being years");
    float age PARAMETER(parameter_unit_year, 0.0F, 200.0F, "Time since painting. Zero leaves the prior finish and defects specified in the coats");
    float primer PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that age the primer has been failing for") USUAL(0.7F, 1.0F);
    float bare PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that age the metal has been corroding for") USUAL(0.5F, 1.0F);
    float edge_delay PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Exposure before a cut edge or fixing starts to lift the coating, 0 for sealed edges");
    STAGE
} material_painted_metal;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_painted_metal::operator()(const Surface_state substrate) const -> Surface_state {
    const float primer_age = paint.primer.film.thickness > 0.0F ? age * primer : age;
    const float bare_metal_age = failure.sites.speed > 0.0F ? metal::min(primer_age, age * bare) : 0.0F;
    const Surface_state bare_surface = substrate >> metal;
    const Front opened = bare_metal_age > 0.0F ? failure(bare_surface, bare_metal_age, edge_delay) : Front{};
    const Front exposure = corrosion.age > 0.0F ? Front{.age = corrosion.age + max(opened.age, 0.0F) * opened.covered, .covered = 1.0F} : opened;
    const Surface_state exposed = corrosion.over(bare_surface, exposure);
    const Surface_state coated = paint.over(exposed, bare_surface, {failure, age, edge_delay}, primer_age);
    const float reach = saturating_growth(max(opened.depth + opened.radius, 0.0F), corrosion.system.bleed).value;
    const Dual<2> rust_stain = opened.beyond(reach) * (1.0F - opened.covered) * corrosion.system.stain;
    return leaks.over(stained(coated, corrosion.system.outer.matter, rust_stain), bare_surface, failure, bare_metal_age);
}

#endif
