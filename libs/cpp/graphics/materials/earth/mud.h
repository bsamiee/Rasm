#pragma once

#include "graphics/materials/aggregates/fibers.h"
#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/shrinkage.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/numerics/dual.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.5F) material_mud {
    material_matrix mix MEANING("Clay, silt and sand, its grit the gravel left in the soil and its skin what a mold or a wet hand smoothed");
    material_embedded_fibers fibers MEANING("Straw or chaff trodden into it");
    material_shrinkage drying MEANING("Water it lost, which parts it by its depth and the clay in it");
    STAGE
} material_mud;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_mud::operator()(const Surface_state held) const -> Surface_state {
    const Dual<2> lost = max(held.surroundings.worn, 0.0F);
    return drying.parted(held, 1.0F, [&](const Surface_state host, const Fractured&) { return fibers.bared(mix(host), straight_guide(host.stock, 0.0F, host.period), lost); });
}

#endif
