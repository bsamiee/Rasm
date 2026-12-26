#pragma once

#include "../../shading/primitives.h"
#include "../../shading/spectra.h"
#include "../stage.h"
#include "../structure/crystals.h"
#include "../weathering/growth.h"
#include "../weathering/handling.h"
#include "finishes.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.05F) material_grains {
    material_crystal_phase crystal MEANING("Size, spread and outline of a grain");
    float slope PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Steepest slope a bared grain weathers or etches to, telling grains apart by the light they catch") USUAL(0.02F, 0.2F);
    float twinning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the grains crossed by annealing twins");
    float twin PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Mean width of a twin over that of its grain") USUAL(0.1F, 0.5F);
    uint32_t seed MEANING("Draw of the ingot");
    STAGE
} material_grains;

typedef struct ROLE(wear, 0.2F) material_tarnish {
    material_matter matter MEANING("Oxide or sulfide of the film, whose index colors it by interference while it is thin and whose own color shows as it hides");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.00001F, "Mean thickness grown in air, 0 leaving the metal bright") USUAL(0.0F, 0.0000002F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Standard deviation of the thickness between patches, in halvings and doublings") USUAL(0.0F, 0.8F);
    float size PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Distance between patches") USUAL(0.03F, 0.5F);
    float rubbed PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth over which the film halves toward the crests hands and cloths reach, 0 wearing it evenly") USUAL(0.0F, 0.001F);
    float dulling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness that polish, oil and oxide add in the hollows hands and cloths do not reach") USUAL(0.0F, 0.3F);
    uint32_t seed MEANING("Draw of the patches");
    STAGE
} material_tarnish;

typedef struct ROLE(substance, 0.2F) material_alloy {
    metal_conductor metal MEANING("Measured index and extinction by wavelength");
    material_grains grains MEANING("Crystals of the ingot, seen where the finish bares them");
    material_tarnish tarnish MEANING("Film the alloy grows indoors");
#ifdef __METAL_VERSION__
    auto substrate(const struct Surface_state held) const -> struct Surface_state;
#endif
    STAGE
} material_alloy;

typedef struct ROLE(substance, 0.2F) material_metal {
    material_alloy alloy;
    material_finish finish;
    material_scratches marks MEANING("Stray scratches left by handling, 0 dense for none");
    material_fingerprints prints MEANING("Prints of the hands that carried it, 0 shared for none");
    STAGE
} material_metal;

#ifdef __METAL_VERSION__

#include "../../shading/optics.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_grains::operator()(const Surface_state held) const -> Surface_state {
    const material_crystals ingot{.confluent = 1U, .seed = seed};
    const Surface_location at = held.stock;
    const Tooled_relief level{Dual<2>(0.0F), float3(0.0F)};
    const auto bared = [&](const Tooled_relief sum, const Crystallite grain, const Dual<2> share) {
        const float4 draw = unit_draws(pcg(uint4(grain.key, 0U, 0U, 0U)));
        const Lamella band = grain.lamella(float3(bearing(M_PI_F * draw.x), 0.0F) * grain.frame, crystal.size * twin, 1.0F, 0.0F, at);
        const float side = draw.w < twinning && (band.index & 1) != 0 ? 1.0F - 2.0F * band.resolved : 1.0F;
        const float3 tilt(slope * side * metal::sqrt(draw.y) * bearing(math_tau * draw.z) * metal::rsqrt(grain.population), 0.0F);
        const float lost = 0.5F * slope * slope * (1.0F - 1.0F / grain.population) * share.value;
        return sum + Tooled_relief{Dual<2>(metal::dot(grain.frame * grain.local, tilt), at.differential(tilt)) * share.value, even_spread(at, lost)};
    };
    const auto weathered = [&] { return grown<2, 1U>(ingot, [&](const uint) { return crystal; }, at, Crystal_setting{float3(0.0F, 0.0F, 1.0F), 0.0F}, level, bared); };
    const Tooled_relief facets = slope > 0.0F ? weathered() : level;
    return held.with<&Surface_state::surface>(roughened(held.surface, facets.spread, at)).raised(facets.height);
}

inline auto material_tarnish::operator()(const Surface_state held) const -> Surface_state {
    const auto filmed = [&] {
        constexpr float roughest = 0.5F;
        const float sheltered = rubbed > 0.0F ? metal::clamp(-held.height.value / rubbed, -1.0F, 1.0F) : 0.0F;
        const float film = thickness * uneven(held.stock.point, size, roughest, M_LN2_F * spread, held.stock.footprint(), seed) * metal::exp2(sheltered);
        const metal_surface_properties oxidized = shade_deposit(held.surface, matter, {film, 0.0F, {}, 0.0F});
        const auto surface = with<&metal_surface_properties::roughness>(oxidized, metal::min(oxidized.roughness + dulling * metal::max(sheltered, 0.0F), 1.0F));
        return held.with<&Surface_state::surface, &Surface_state::oxide>(surface, metal::max(held.oxide, 1.0F - safe_div(surface.conductor.a, held.surface.conductor.a, 1.0F)));
    };
    return thickness > 0.0F ? filmed() : held;
}

inline auto material_alloy::substrate(const Surface_state held) const -> Surface_state {
    const auto surface = with<&metal_surface_properties::conductor, &metal_surface_properties::edge>(held.surface, float4(float3(metal.reflectance), 1.0F), metal.edge);
    return held.replaced(surface, 1.0F, held.constituent);
}

inline auto material_alloy::operator()(const Surface_state held) const -> Surface_state { return substrate(held) >> grains >> tarnish; }

inline auto material_metal::operator()(const Surface_state held) const -> Surface_state {
    material_grains bared = alloy.grains;
    bared.slope *= finish.etch;
    const Dual<2> waves = finish.swell(held.stock);
    const Surface_state made = finish.worked(alloy.substrate(held), waves) >> bared;
    const Surface_state marked = made >> marks;
    const Dual<2> relief = marked.height - held.height - waves;
    const Surface_state aired = (marked.with<&Surface_state::height>(relief) >> alloy.tarnish).with<&Surface_state::height>(marked.height);
    return prints.share > 0.0F ? aired >> prints : aired;
}

#endif
