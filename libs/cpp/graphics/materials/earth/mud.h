#pragma once

#include "graphics/materials/aggregates/fibers.h"
#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/cement/concrete.h"
#include "graphics/materials/layouts/joints.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/application.h"
#include "graphics/materials/structure/shrinkage.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/relief.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.5F) material_mud {
    material_matrix mix MEANING("Clay, silt and sand, its grit the gravel left in the soil and its skin what a mold or a wet hand smoothed");
    material_embedded_fibers fibers MEANING("Straw or chaff trodden into it");
    material_shrinkage drying MEANING("Water it lost, which parts it by its depth and the clay in it");
    STAGE
} material_mud;

typedef struct ROLE(substance, 1.0F) material_mud_wall {
    material_mud body MEANING("Mud the blocks were molded from or the wall was piled in");
    material_units blocks MEANING("Blocks dried or pressed before they were laid, without a size for mud piled wet");
    material_joint joint MEANING("Section of the mortar between the blocks");
    material_mud mortar MEANING("Mud the blocks are bedded in, the body where none is stated");
    material_lifts courses MEANING("Courses piled one on the other, each left to stiffen before the next");
    material_application paring MEANING("Cuts of the spade or passes of the hand that trimmed the face");
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of tone between blocks") USUAL(0.02F, 0.2F);
    STAGE
} material_mud_wall;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_mud::operator()(const Surface_state held) const -> Surface_state {
    const Dual<2> lost = max(held.surroundings.worn, 0.0F);
    return drying.parted(held, 1.0F, [&](const Surface_state host, const Fractured&) {
        const Surface_state plain = mix.formed(host, {.wear = 1.0F - exp(-lost / metal::max(mix.relief, finest_relief))}).surface();
        return fibers.bared(plain, straight_guide(host.stock, 0.0F), lost);
    });
}

inline auto material_mud_wall::operator()(const Surface_state held) const -> Surface_state {
    const material_mud pointing = mortar.mix.body.stated() ? mortar : body;
    const auto masonry = [&] {
        const Surface_state block = blocks.laid(held);
        const float tone = lognormal(variety, normal_quantile(unit_draws(block.element, 1U).x));
        const Surface_state molded = body(block);
        const Surface_state unit = molded.with<&Surface_state::surface, &Surface_state::element, &Surface_state::edge, &Surface_state::constituent>(
            recolored(molded.surface, molded.surface.base.rgb * tone), block.element, block.edge, held.constituent);
        const Surface_state bed = joint.bedded(block).with<&Surface_state::constituent>(held.constituent + 1U);
        return pierced(pointed(unit, pointing(bed)));
    };
    const Surface_state wall = metal::all(blocks.size > 0.0F) ? masonry() : body(held) >> courses;
    return wall >> paring;
}

#endif
