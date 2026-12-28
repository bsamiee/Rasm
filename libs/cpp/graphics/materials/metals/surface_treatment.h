#pragma once

#include "alloys.h"
#include "finishes.h"
#include "graphics/materials/coatings/films.h"
#include "graphics/materials/stage.h"
#include "heat.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.2F) material_treated_metal {
    material_coating coating MEANING("What was grown, fired or sprayed on it: oxide with its dye, enamel, lacquer or mill scale");
    material_metal metal;
    material_heat_tint tint MEANING("Color that heat left on the bare metal");
    material_metal_finish rework MEANING("Tool taken to it after that, through the coat to the metal where it goes deep enough");
    material_glow glow MEANING("Heat it still holds");
    STAGE
} material_treated_metal;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_treated_metal::operator()(const Surface_state held) const -> Surface_state {
    const auto tinted = [&](const Surface_state made) { return tint.over(made, -made.recess.value); };
    const auto formed = [&](const Surface_state at) { return tinted(metal(at)); };
    const Surface_state bare = metal(held);
    const Leveled_substrate under = leveled(held, coating.film.thickness > 0.0F ? coating.film.leveling : 0.0F, tinted(bare), formed);
    const Surface_state coated = coating.over(under.substrate, under.smoothed_height, under.substrate.wear);
    const auto reworked = [&] {
        const float oxide = under.substrate.surface.film_weight > 0.0F ? under.substrate.surface.film_thickness * 1.0e-6F : 0.0F;
        const float cover = metal::max(coated.coat.value - under.substrate.coat.value, 0.0F);
        return rework.through(coated, bare, cover + oxide);
    };
    return glow(rework.tool.share > 0.0F ? reworked() : coated);
}

#endif
