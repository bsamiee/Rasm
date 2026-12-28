#pragma once

#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.05F) SUBJECT(pattern) material_foaming {
    material_marks_rows cells
        MEANING("Generations of cells from the largest, each of a size and depth of its own. Walls stand where two cells of the first meet. Later ones lie on the floors of those before: "
                "openings into the cells behind, or below a depth of 0 films that close a cell part of the way down");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the foam rose in, along which cells are long");
    float irregularity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of an outline over half the width of the largest cells") USUAL(0.0F, 0.3F);
    float closing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the cells a molded face closes, the rest as much shallower. 1 for a sound skin");
    float skin PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth over which that falls to 0.37 as a blade goes in, 0 where the foam is alike all through") USUAL(0.0F, 0.01F);
    float glow PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Further times light meets the walls of the deepest cells before it leaves") USUAL(0.0F, 2.0F);
    STAGE
} material_foaming;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_foaming::operator()(const Surface_state held) const -> Surface_state {
    const auto opened = [&] {
        constexpr float floors = 0.5F;
        const material_marks largest = cells.first[0];
        const Dual<2> cut = max(held.surroundings.worn, 0.0F);
        const Surface_location whole = held.stock.moved(held.stock.normal(), cut);
        const auto axes = metal::transpose(shading::basis(whole.normal(), float3(1.0F, 0.0F, 0.0F)));
        const Surface_location face = axes * whole;
        const float width = largest.size * metal::exp2(-largest.stretch);
        const auto strayed = [&](const uint stream) { return undulation(face, float3(0.5F * width), branch(largest.seed, stream)) * (0.5F * irregularity * width); };
        const Surface_location at = irregularity > 0.0F ? face.moved(float3(1.0F, 0.0F, 0.0F), strayed(1U)).moved(float3(0.0F, 1.0F, 0.0F), strayed(2U)) : face;
        const auto open = [&](const Surface_location place) -> Dual<2> {
            const Dual<2> below = max(cut - place.along(float3(0.0F, 0.0F, 1.0F)) + face.point.z, 0.0F);
            return 1.0F - (skin > 0.0F ? exp(below * (-1.0F / skin)) : Dual<2>(1.0F)) * closing;
        };
        const Dual<2> sunk = fold(Steps<field_rows_limit>(cells.count), Dual<2>(), [&](const uint index, const Dual<2> before) {
            const material_marks generation = cells.first[index];
            const Dual<2> own = generation.landed(at, turn, open, 1.0F).rise;
            return index > 0U ? max(before - own * smoothstep(0.0F, floors * width * largest.depth, before), 0.0F) : -own;
        }) * open(face);
        const Dual<2> buried = saturate(sunk / (width * largest.depth));
        const auto deepened = [&](const auto reflected) { return metal::powr(metal::max(reflected, 0.0F), 1.0F + glow * buried.value); };
        const auto shaded =
            with<&metal_surface_properties::conductor>(recolored(held.surface, deepened(held.surface.base.rgb)), float4(deepened(held.surface.conductor.rgb), held.surface.conductor.a));
        return held.raised(-sunk).with<&Surface_state::surface, &Surface_state::conductor, &Surface_state::pores, &Surface_state::pore_depth>(
            shaded, held.conductor.mapped(deepened), max(held.pores, buried), max(held.pore_depth, safe_div(sunk, buried)));
    };
    return cells.count > 0U && cells.first[0].active() && cells.first[0].depth > 0.0F ? opened() : held;
}

#endif
