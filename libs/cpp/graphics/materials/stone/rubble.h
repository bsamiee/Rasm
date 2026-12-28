#pragma once

#include "graphics/materials/ground/granular.h"
#include "graphics/materials/layouts/joints.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/detachment.h"
#ifdef __METAL_VERSION__
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 2.0F) material_rubble {
    material_units units;
    material_granular stone MEANING("Rock the units were broken from: its groundmass with the split face as swell, and mineral grains the face cuts through");
    material_rind rind MEANING("Weathered skin of a stone, spalled off in places");
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of tone between stones") USUAL(0.05F, 0.35F);
    material_pointing pointing MEANING("Mortar between the stones and how a hand left it");
    STAGE
} material_rubble;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_rubble::operator()(const Surface_state held) const -> Surface_state {
    const Laid_unit laid = units.laid(held);
    const Surface_state block = laid.state;
    const float tone = lognormal(variety, normal_quantile(unit_draws(pcg(uint4(block.element, rind.loss.seed, 1U, 0U))).x));
    const Surface_state split = block >> stone >> rind;
    const Surface_state faced = split.with<&Surface_state::surface, &Surface_state::element, &Surface_state::edge, &Surface_state::constituent>(
        recolored(split.surface, split.surface.base.rgb * tone), block.element, block.edge, 0U);
    return laid.clipped(faced >> pointing);
}

#endif
