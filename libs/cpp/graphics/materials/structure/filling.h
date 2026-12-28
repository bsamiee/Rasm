#pragma once

#include "constituents.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "roughness.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.3F) material_filling {
    material_constituent filler MEANING("Resin, cement, lime, wax or putty pressed into the open pores, and into cuts where grooves asks for it, and wiped level");
    material_patches place MEANING("Pores it reached, all of them at a share of 1, the rest left open where it missed or fell out");
    float sinking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the depth of a pore it sank below the face as it dried") USUAL(0.0F, 0.5F);
    float least PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Shallowest hole it was pressed into, 0 for every pore, past their depth for splits, checks and tunnels alone") USUAL(0.0F, 0.004F);
    float grooves PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the depth of a cut or an engraving it fills, 1 wiped level with the ground around it, 0 for the pores alone");
    float veil PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the softest face between the pores that it clouds, hard matter being wiped clean") USUAL(0.0F, 0.7F);
    STAGE
} material_filling;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/noise.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_filling::operator()(const Surface_state held) const -> Surface_state {
    constexpr float clinging = 5.0e-5F;
    constexpr float wiped = 0.43F;
    constexpr float softest = 0.15F;
    const Dual<2> area = place.share < 1.0F ? place(held.site) : Dual<2>(1.0F);
    const float worn = metal::max(held.surroundings.worn.value, 0.0F);
    const auto entered = [&](const Dual<2> hole) -> float {
        return hole.value > 0.0F ? metal::smoothstep(0.5F * least, metal::max(least, FLT_MIN), hole.value) * metal::saturate(1.0F - worn / hole.value) : 0.0F;
    };
    const auto risen = [&](const Dual<2> hole, const float sunk) { return hole - max(hole * sunk - worn, 0.0F); };
    const float softness = metal::saturate((wiped - held.hardness.value) / (wiped - softest));
    const Dual<2> pored = held.opened() * area * entered(held.pore_depth);
    const Dual<2> cut = grooves > 0.0F ? positive_share(held.recess - finest_relief) * area * entered(held.recess) : Dual<2>();
    const Dual<2> filled = cut + pored * (1.0F - cut);
    const Dual<2> clouded = area * (veil * softness * softness * metal::exp(-worn / clinging));
    const Dual<2> covered = max(filled, clouded);
    const auto level = [&] {
        const Dual<2> groove = cut.value > 0.0F ? risen(held.recess, 1.0F - grooves) * cut : Dual<2>();
        return held.replaced(filler.surface(held.surface), covered, held.constituent)
            .with<&Surface_state::pores, &Surface_state::cells, &Surface_state::hardness, &Surface_state::recess>(
                held.pores - (1.0F - held.cells.field()) * filled, held.cells, mix(held.hardness, filler.resistance(held.hardness), filled), held.recess - groove)
            .raised(risen(held.pore_depth, sinking) * pored + groove);
    };
    return filler.stated() && covered.value > 0.0F ? level() : held;
}

#endif
