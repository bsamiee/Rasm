#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/weathering/growth.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 0.2F) SUBJECT(age) material_tarnish {
    material_deposit matter MEANING("Oxide or sulfide of the film, whose index colors it by interference while it is thin and whose own color shows as it hides");
    float age PARAMETER(parameter_unit_year, 0.0F, 500.0F, "Time the film has aged since the last polish, 0 for a fresh film");
    float thickness PARAMETER(parameter_unit_micrometer, 0.0F, 10.0F, "Mean thickness grown in air, 0 leaving the metal bright") USUAL(0.0F, 0.2F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Standard deviation of the thickness between patches, in halvings and doublings") USUAL(0.0F, 0.8F);
    float size PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Distance between patches") USUAL(0.03F, 0.5F);
    float rubbed PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth over which the film halves toward the crests hands and cloths reach, 0 wearing it evenly") USUAL(0.0F, 0.001F);
    float dulling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness that polish, oil and oxide add in the hollows hands and cloths do not reach") USUAL(0.0F, 0.3F);
    uint32_t seed SEED("Draw of the patches");
#ifdef __METAL_VERSION__
    auto over(const struct Surface_state held, const float relief) const -> struct Surface_state;
#endif
    STAGE
} material_tarnish;

typedef struct ROLE(substance, 0.2F) material_alloy {
    metal_conductor metal MEANING("Measured index and extinction by wavelength");
    float hardness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mohs over 10, which decides how deep a scratch goes and how fast an edge wears, 0 keeping that of the surface beneath")
        USUAL(0.15F, 0.9F);
    STAGE
} material_alloy;

#ifdef __METAL_VERSION__

#include "graphics/shading/light/optics.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_tarnish::over(const Surface_state held, const float relief) const -> Surface_state {
    const auto filmed = [&] {
        constexpr float micrometer = 1.0e-6F;
        const float sheltered = rubbed > 0.0F ? metal::clamp(-relief / rubbed, -1.0F, 1.0F) : 0.0F;
        const float film = micrometer * thickness * uneven(held.stock, size, M_LN2_F * spread, seed).value * metal::exp2(sheltered);
        const bool parted = size > 0.0F && matter.separation > 0.0F;
        const auto strewn = [&](const uint lane) {
            return parted ? rough(held.stock, patch_wavelength * size, brownian, branch(seed, lane)) : Dual<2>(0.0F, float2(0.0F), metal::float2x2(0.0F), 1.0F);
        };
        const Dual<2> first = strewn(1U);
        const Dual<2> second = strewn(2U);
        const float seen = 1.0F - first.variance;
        const float2 local = safe_div(float2(first.value, second.value), float2(metal::sqrt(seen)));
        const float separation = matter.separation * metal::sqrt(seen / (1.0F + matter.separation * matter.separation * (1.0F - seen)));
        const Deposit layer{film, age, {0.0F, local.x, local.y}, metal::max(-relief, 0.0F)};
        const Band_spectrum reflected = matter.scattering > 0.0F ? held.metal_bands() : Band_spectrum(1.0F);
        const metal_surface_properties oxidized = shade_deposit(held.surface, with<&material_deposit::separation>(matter, separation), layer, reflected);
        const auto whole = with<&metal_surface_properties::roughness>(oxidized, metal::min(oxidized.roughness + dulling * metal::max(sheltered, 0.0F), 1.0F));
        const float gone = metal::saturate(safe_div(held.surroundings.worn.value, film));
        const auto surface = gone > 0.0F ? phase_mixed(whole, held.surface, gone) : whole;
        return held.with<&Surface_state::surface, &Surface_state::oxide>(surface, metal::max(held.oxide, 1.0F - safe_div(surface.conductor.a, held.surface.conductor.a, 1.0F)));
    };
    return thickness > 0.0F ? filmed() : held;
}

inline auto material_tarnish::operator()(const Surface_state held) const -> Surface_state { return over(held, -held.recess.value); }

inline auto material_alloy::operator()(const Surface_state held) const -> Surface_state {
    const auto surface = with<&metal_surface_properties::conductor, &metal_surface_properties::edge>(held.surface, float4(float3(metal.reflectance), 1.0F), metal.edge);
    const auto reflectance = [&](const Wavelengths at) { return 1.0F - metal.absorptance(at); };
    const auto solid = hardness > 0.0F ? held.with<&Surface_state::hardness, &Surface_state::body_hardness>(Dual<2>(hardness), 0.0F) : held;
    return solid.with<&Surface_state::conductor>(metal.measured() ? Band_spectrum::sampled(reflectance) : Band_spectrum()).replaced(surface, 1.0F, held.constituent);
}

#endif
