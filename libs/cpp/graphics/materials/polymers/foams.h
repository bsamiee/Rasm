#pragma once

#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/impressions.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.05F) SUBJECT(pattern) material_foaming {
    material_marks cells
        MEANING("Cells a blade opened, walls standing where one meets the next. Smaller ones that nest in them are the openings into the cells behind, and a full spread of their depth "
                "leaves some closed by a film");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the foam rose in, along which cells are long");
    float irregularity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of an outline over half the width of the largest cells") USUAL(0.0F, 0.3F);
    float skin PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far a closed skin levels the cells at the face");
    float glow PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Further times light meets the walls of the deepest cells before it leaves") USUAL(0.0F, 2.0F);
    STAGE
} material_foaming;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_foaming::operator()(const Surface_state held) const -> Surface_state {
    const auto opened = [&] {
        const float width = cells.size * metal::exp2(-cells.stretch);
        const auto strayed = [&](const uint stream) { return undulation(held.stock, float3(0.5F * width), branch(cells.seed, stream)) * (0.5F * irregularity * width); };
        const Surface_location at = irregularity > 0.0F ? held.stock.moved(float3(1.0F, 0.0F, 0.0F), strayed(1U)).moved(float3(0.0F, 1.0F, 0.0F), strayed(2U)) : held.stock;
        const Dual<2> sunk = cells.landed(at, turn).rise * (skin - 1.0F);
        const Dual<2> buried = saturate(sunk / (width * cells.depth));
        const auto deepened = [&](const auto reflected) { return metal::powr(metal::max(reflected, 0.0F), 1.0F + glow * buried.value); };
        const auto shaded =
            with<&metal_surface_properties::conductor>(recolored(held.surface, deepened(held.surface.base.rgb)), float4(deepened(held.surface.conductor.rgb), held.surface.conductor.a));
        return held.raised(-sunk).with<&Surface_state::surface, &Surface_state::conductor, &Surface_state::pores, &Surface_state::pore_depth>(
            shaded, held.conductor.mapped(deepened), max(held.pores, buried), max(held.pore_depth, safe_div(sunk, buried)));
    };
    return cells.active() && cells.depth > 0.0F && skin < 1.0F ? opened() : held;
}

#endif
