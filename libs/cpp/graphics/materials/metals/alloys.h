#pragma once

#include "finishes.h"
#include "graphics/materials/loss.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/crystals.h"
#include "graphics/materials/weathering/growth.h"
#include "graphics/materials/weathering/handling.h"
#include "graphics/materials/weathering/soiling.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.05F) material_grains {
    material_crystal_habit crystal MEANING("Size, spread and outline of a grain");
    float slope PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Steepest slope a bared grain weathers or etches to, telling grains apart by the light they catch") USUAL(0.02F, 0.2F);
    float twinning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the grains crossed by annealing twins");
    float twin PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Mean width of a twin over that of its grain") USUAL(0.1F, 0.5F);
    uint32_t seed MEANING("Draw of the ingot");
    STAGE
} material_grains;

typedef struct ROLE(wear, 0.2F) material_tarnish {
    material_deposit matter MEANING("Oxide or sulfide of the film, whose index colors it by interference while it is thin and whose own color shows as it hides");
    float age PARAMETER(parameter_unit_year, 0.0F, 500.0F, "Time the film has aged since the last polish, 0 for a fresh film");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.00001F, "Mean thickness grown in air, 0 leaving the metal bright") USUAL(0.0F, 0.0000002F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Standard deviation of the thickness between patches, in halvings and doublings") USUAL(0.0F, 0.8F);
    float size PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Distance between patches") USUAL(0.03F, 0.5F);
    float rubbed PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth over which the film halves toward the crests hands and cloths reach, 0 wearing it evenly") USUAL(0.0F, 0.001F);
    float dulling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness that polish, oil and oxide add in the hollows hands and cloths do not reach") USUAL(0.0F, 0.3F);
    uint32_t seed MEANING("Draw of the patches");
#ifdef __METAL_VERSION__
    auto over(const struct Surface_state held, const float relief) const -> struct Surface_state;
#endif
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

#include "graphics/shading/light/optics.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_grains::operator()(const Surface_state held) const -> Surface_state {
    const material_crystals ingot{.confluent = 1U, .seed = seed};
    const Surface_location at = held.stock;
    const auto exposed = [&](const Crystallite grain) -> Dual<2> {
        const float4 draw = unit_draws(grain.key);
        const float3 tilt(slope * metal::sqrt(draw.y) * bearing(math_tau * draw.z), 0.0F);
        const auto plane = [&](const float3 normal) { return Dual<2>(metal::dot(grain.frame * grain.local, normal), at.differential(normal)); };
        const auto twinned = [&]() -> Dual<2> {
            const float3 axis(bearing(M_PI_F * draw.x), 0.0F);
            const float pitch = crystal.size * twin;
            const Lamella band = grain.lamella(axis * grain.frame, pitch, 0.0F, 0.0F, at);
            const float across = metal::dot(tilt, axis);
            const float sign = (band.index & 1) != 0 ? -1.0F : 1.0F;
            const Dual<2> ridge = (band.place - 0.5F) * (pitch * across * sign * band.resolved);
            return plane(tilt - across * axis) + ridge + hidden(at.along(axis), across * across, band.resolved);
        };
        return draw.w < twinning && twin > 0.0F ? twinned() : plane(tilt);
    };
    const auto bared = [&](const Dual<2> before, const Crystallite grain, const Dual<2> share) -> Dual<2> {
        const Dual<2> facet = grain.reach > 0.0F ? exposed(grain) : at.hidden(0.5F * slope * slope);
        return mix(before, facet, with<&Dual<2>::variance>(share, share.value * (1.0F - share.value)));
    };
    const auto weathered = [&] {
        return held.raised(grown<2, 1U>(
            ingot, [&](const uint) { return material_crystal_phase{.habit = crystal, .population = {.share = 1.0F}}; }, at, Crystal_setting{float3(0.0F, 0.0F, 1.0F), 0.0F}, Dual<2>(), bared));
    };
    return slope > 0.0F && crystal.size > 0.0F ? weathered() : held;
}

inline auto material_tarnish::over(const Surface_state held, const float relief) const -> Surface_state {
    const auto filmed = [&] {
        constexpr float roughest = 0.5F;
        const float sheltered = rubbed > 0.0F ? metal::clamp(-relief / rubbed, -1.0F, 1.0F) : 0.0F;
        const bool varied = size > 0.0F && (spread > 0.0F || matter.separation > 0.0F);
        const Wander patches = varied ? wander(held.stock.point, size, roughest, 1.0F, held.stock.footprint(), seed) : Wander{.seen = 0.0F};
        const float film = thickness * patches.uneven(0)(M_LN2_F * spread) * metal::exp2(sheltered);
        const float2 local = safe_div(patches.standard().yz, float2(metal::sqrt(patches.seen)));
        const float separation = matter.separation * metal::sqrt(patches.seen / (1.0F + matter.separation * matter.separation * (1.0F - patches.seen)));
        const Deposit layer{film, age, {0.0F, local.x, local.y}, metal::max(-relief, 0.0F)};
        const Band_spectrum reflected = matter.scattering > 0.0F ? held.metal_bands() : Band_spectrum(1.0F);
        const metal_surface_properties oxidized = shade_deposit(held.surface, with<&material_deposit::separation>(matter, separation), layer, reflected);
        const auto surface = with<&metal_surface_properties::roughness>(oxidized, metal::min(oxidized.roughness + dulling * metal::max(sheltered, 0.0F), 1.0F));
        const Band_spectrum passed = Band_spectrum::reflecting(safe_div(surface.conductor.rgb, held.surface.conductor.rgb, float3(1.0F)));
        return held.with<&Surface_state::surface, &Surface_state::conductor, &Surface_state::oxide>(
            surface, held.conductor * passed, metal::max(held.oxide, 1.0F - safe_div(surface.conductor.a, held.surface.conductor.a, 1.0F)));
    };
    return thickness > 0.0F ? filmed() : held;
}

inline auto material_tarnish::operator()(const Surface_state held) const -> Surface_state { return over(held, -held.recess.value); }

inline auto material_alloy::substrate(const Surface_state held) const -> Surface_state {
    const auto surface = with<&metal_surface_properties::conductor, &metal_surface_properties::edge>(held.surface, float4(float3(metal.reflectance), 1.0F), metal.edge);
    const auto reflectance = [&](const Wavelengths at) { return 1.0F - metal.absorptance(at); };
    return held.with<&Surface_state::conductor>(metal.measured() ? Band_spectrum::sampled(reflectance) : Band_spectrum()).replaced(surface, 1.0F, held.constituent);
}

inline auto material_alloy::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state made = substrate(held) >> grains;
    return tarnish.over(made, -made.recess.value);
}

inline auto material_metal::operator()(const Surface_state held) const -> Surface_state {
    const Worked_metal made = finish.worked(alloy.substrate(held));
    const material_grains bared = with<&material_grains::slope>(alloy.grains, alloy.grains.slope * made.open);
    const Surface_state grained = bared(made.state);
    const Surface_state marked = marks.strokes.active() ? worn_by(grained, marks) : grained;
    const Surface_state aired = alloy.tarnish.over(marked, marked.height.value - made.state.height.value - made.state.recess.value);
    return prints.share > 0.0F ? prints(aired) : aired;
}

#endif
