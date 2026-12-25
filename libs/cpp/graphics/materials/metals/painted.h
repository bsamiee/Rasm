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
