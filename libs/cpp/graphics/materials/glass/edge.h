#pragma once

#include "graphics/materials/layouts/unit_finish.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/structure/constituents.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.1F) material_glass_edge {
    material_bevel bevel MEANING("Arris or bevel cut on the edge, and the shells broken from it");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness the wheel left there, 0 once polished") USUAL(0.0F, 0.6F);
    float frosting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light a ground edge scatters");
    float light PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Glass that light running along the sheet has crossed when it leaves by the edge, 0 for none") USUAL(0.0F, 0.1F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance inside the edge over which that light shows") USUAL(0.001F, 0.02F);
    STAGE
} material_glass_edge;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_glass_edge::operator()(const Surface_state held) const -> Surface_state {
    const auto worked = [&] {
        const Surface_state cut = held >> bevel;
        const float width = bevel.section.width;
        const float inside = unit_coverage(cut.edge).value;
        const float ground = width > 0.0F ? inside * unit_coverage(-(cut.edge + width)).value * (1.0F - cut.wear) : 0.0F;
        const float crossed = light * inside * metal::exp(safe_div(metal::min(cut.edge.value, 0.0F), reach, -INFINITY));
        const bool clear = cut.surface.transmission.a > 0.0F && crossed > 0.0F;
        const auto lit = clear ? material_constituent::of(cut.surface).filling(cut.surface, cut.surface.thickness + crossed) : cut.surface;
        const auto polished = phase_mixed(lit, with<&metal_surface_properties::roughness>(lit, roughness), ground);
        const auto milled = phase_mixed(polished, with<&metal_surface_properties::roughness>(beneath(lit, float3(1.0F)), 1.0F), ground * frosting);
        return cut.with<&Surface_state::surface>(milled);
    };
    return bevel.section.width > 0.0F || bevel.section.chips.share > 0.0F || light * reach > 0.0F ? worked() : held;
}

#endif
