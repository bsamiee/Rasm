#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/solids.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.5F) material_cover_glass {
    material_constituent glass MEANING("Glass, and what holds it down");
    material_face face MEANING("Its near face");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Thickness of the sheet, 0 for none") USUAL(0.002F, 0.01F);
    STAGE
#ifdef __METAL_VERSION__
    auto laid(const Surface_state held, const Dual<2> level) const -> Surface_state;
#endif
} material_cover_glass;

#ifdef __METAL_VERSION__

#include "graphics/materials/weathering/liquids.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_cover_glass::laid(const Surface_state held, const Dual<2> level) const -> Surface_state {
    const auto covered = [&] {
        const Dual<2> top = level + face(held.site, face.seed) + thickness;
        return held.with<&Surface_state::surface, &Surface_state::coat>(submerged(held.surface, glass, face.roughness, metal::max(top.value - held.coat.value, 0.0F)), top);
    };
    return thickness > 0.0F ? covered() : held;
}

[[gnu::always_inline]] inline auto material_cover_glass::operator()(const Surface_state held) const -> Surface_state { return laid(held, held.coat); }

#endif
