#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.3F) SUBJECT(joints) material_filling {
    material_constituent filler MEANING("Resin, cement, lime, wax or putty pressed into the open pores, and into cuts where grooves asks for it, and wiped level");
    material_patches place MEANING("Pores it reached, all of them at a share of 1, the rest left open where it missed or fell out") PER_SURFACE;
    float sinking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the depth of a pore it sank below the face as it dried") USUAL(0.0F, 0.5F);
    float least PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Shallowest hole it was pressed into, 0 for every pore, past their depth for splits, checks and tunnels alone") USUAL(0.0F, 0.004F);
    float grooves PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the depth of a cut or an engraving it fills, 1 wiped level with the ground around it, 0 for the pores alone");
    float veil PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the softest face between the pores that it clouds, hard matter being wiped clean") USUAL(0.0F, 0.7F);
    STAGE
} material_filling;

typedef struct ROLE(finish, 0.3F) SUBJECT(light) material_oiling {
    packed_float3 tint COLOR("Color light keeps on one pass through the oil in a body of half its volume, linear Rec.709");
    float ior PARAMETER(
        parameter_unit_one, 1.0F, 2.0F, "Index of refraction of what fills the pores, which deepens a body as they stop scattering light. 1 for a water stain or fumes that leave air in them")
        USUAL(1.43F, 1.5F);
    float uptake PARAMETER(parameter_unit_one,
        0.0F,
        4.0F,
        "Share of the hollow volume it fills, the walls of an open pore drinking first, past 1 where a body holds more between its fibers than its pores show, as leather does") USUAL(0.0F, 1.0F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth it would reach in a body all hollow, a face worn past it showing dry again") USUAL(0.0001F, 0.003F);
    float pull PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of it bending drives out of strained creases, which pales them");
    float burnish PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the roughness polishing takes from the high places between the pores") USUAL(0.0F, 0.8F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the skin rubbed oil leaves, 0 keeping that of the body") USUAL(0.2F, 0.5F);
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light it reflects in a second, wider lobe") USUAL(0.4F, 0.9F);
    float haze_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of that lobe, from the first at 0 to matte at 1");
    STAGE
} material_oiling;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_filling::operator()(const Surface_state held) const -> Surface_state {
    const auto applied = [&]() __attribute__((always_inline)) {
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
        const Dual<2> open = held.opened();
        const float reached = entered(held.pore_depth);
        const Dual<2> pored = open * area * reached;
        const Dual<2> cut = grooves > 0.0F ? positive_share(held.recess - finest_relief) * area * entered(held.recess) : Dual<2>();
        const Dual<2> filled = cut + pored * (1.0F - cut);
        const Dual<2> clouded = area * (veil * softness * softness * metal::exp(-worn / clinging));
        const Dual<2> covered = max(filled, clouded);
        const auto level = [&]() __attribute__((always_inline)) {
            const Dual<2> groove = cut.value > 0.0F ? risen(held.recess, 1.0F - grooves) * cut : Dual<2>();
            const Dual<2> cells = held.cells.field();
            const Dual<2> pores = (held.pores - (1.0F - cells) * pored) * (1.0F - cut);
            const Dual<2> rise = risen(held.pore_depth, sinking) * pored + groove;
            const float times = safe_div(2.0F * (open.value * held.pore_depth.value + held.recess.value * cut.value) - rise.value, rise.value);
            const float bare = metal::saturate(safe_div(held.pores.value - pored.value, 1.0F - pored.value));
            const float drinking = safe_div((filled.value - cut.value) * cells.value + (covered.value - filled.value) * bare, covered.value);
            return held.with<&Surface_state::pores>(Dual<2>(bare))
                .replaced(filler.surface(held.surface), covered, held.constituent, drinking)
                .with<&Surface_state::pores, &Surface_state::cells, &Surface_state::pore_light, &Surface_state::hardness, &Surface_state::recess>(
                    pores, cells * (1.0F - cut), held.pore_light * (1.0F - area * reached), mix(held.hardness, filler.resistance(held.hardness), filled), held.recess - groove)
                .with<&Surface_state::height, &Surface_state::coat>(filled_up(held.height, rise, times), filled_up(held.coat, rise, times));
        };
        return covered.value > 0.0F ? level() : held;
    };
    return filler.stated() ? applied() : held;
}

[[gnu::always_inline]] inline auto material_oiling::operator()(const Surface_state held) const -> Surface_state {
    constexpr float skin = 1.0e-5F;
    constexpr float finest = 1.0e-6F;
    const float worn = metal::max(held.surroundings.worn.value, 0.0F);
    const float hollow = held.pores.value;
    const float drunk = uptake * (1.0F - pull * held.wear) * metal::exp(-worn / metal::max(depth * hollow * hollow, finest));
    const float left = metal::min(drunk, 1.0F);
    const float full = metal::min(drunk * hollow, 1.0F);
    const auto soaked = [&]() __attribute__((always_inline)) {
        const Dual<2> open = held.opened();
        const auto filled = graphics::shading::imbibed(held.surface, full, ior);
        const float polished = filled.roughness * (1.0F - burnish * (1.0F - open.value));
        const auto toned =
            with<&shading_surface_properties::base, &shading_surface_properties::roughness>(filled, float4(filled.base.rgb * metal::powr(float3(tint), 2.0F * full), filled.base.a), polished);
        const auto rubbed = hazed(with<&shading_surface_properties::roughness>(toned, roughness > 0.0F ? roughness : polished), haze, haze_spread);
        const Dual<2> cells = held.cells.field() * (ior > 1.0F ? 1.0F - left : 1.0F);
        return held.with<&Surface_state::surface, &Surface_state::pores, &Surface_state::cells>(
            phase_mixed(toned, rubbed, left * (1.0F - open.value) * metal::exp(-worn / skin)), mix(cells, 1.0F, open), cells);
    };
    return left > 0.0F ? soaked() : held;
}

#endif
