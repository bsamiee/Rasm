#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/crystals.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.1F) material_spangle {
    material_crystal_habit habit MEANING("Size, spread and arms of a crystal");
    material_crystal_population population;
    material_crystals growth;
    material_dendrite dendrite;
    packed_float3 conductor REFLECTANCE("Reflectance of the metal at normal incidence, linear Rec.709");
    float toning PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Spread of the logarithm of that reflectance between crystals") USUAL(0.0F, 0.2F);
    packed_float3 edge REFLECTANCE("Reflectance at 82 degrees over what Schlick's curve gives, linear Rec.709");
    float dulled PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a crystal standing steepest that a film dulls");
    packed_float3 oxide COLOR("Color of that film, linear Rec.709");
    float flat_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a crystal lying flat") USUAL(0.1F, 0.4F);
    float upright_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a crystal standing steepest") USUAL(0.3F, 0.6F);
    float anisotropy PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Stretch of a highlight across ridges too fine to see");
    float ripple PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Height of the waves the bath leaves as it drains");
    float ripple_pitch PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between those waves");
    STAGE
} material_spangle;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_spangle::operator()(const Surface_state substrate) const -> Surface_state {
    constexpr uint ripple_stream = 32U;
    const Surface_location at = substrate.stock;

    struct Spangle_sample {
        Dual<2> relief;
        Dual<2> area;
        float2 grain;
        float tone;
        float spread;
        float dulled;
        float largest;
        uint key;
    };

    const Spangle_sample coated = grown<2, 1U>(
        growth,
        [&](const uint) { return material_crystal_phase{.habit = habit, .population = population}; },
        at,
        fabric_setting(growth),
        Spangle_sample{},
        [&](const Spangle_sample before, const Crystallite crystal, const Dual<2> share) {
            const Dendrite_ridge ridge = ridged(dendrite, habit, crystal, at);
            const float spread = metal::powr(metal::mix(flat_roughness, upright_roughness, ridge.upright), 4.0F);
            const Spangle_sample next{
                ridge.relief, 1.0F, spread * ridge.grain, exponential_draw(toning * metal::rsqrt(crystal.population), crystal.draw.z), spread, dulled * ridge.upright, 1.0F, crystal.key
            };
            const auto joined = [&]() -> Spangle_sample {
                const Dual<2> area = mix(before.area, next.area, share);
                const float part = safe_div(share.value, area.value);
                const float prior = before.largest * (1.0F - part);
                const Dual<2> patch = with<&Dual<2>::variance>(share, share.value * (1.0F - share.value));
                const auto shared = [&](const auto old, const auto fresh) { return metal::mix(old, fresh, part); };
                return {
                    mix(before.relief, next.relief, patch),
                    area,
                    shared(before.grain, next.grain),
                    shared(before.tone, next.tone),
                    shared(before.spread, next.spread),
                    shared(before.dulled, next.dulled),
                    metal::max(prior, part),
                    part > prior || (part == prior && next.key < before.key) ? next.key : before.key
                };
            };
            return share.value < 1.0F ? joined() : next;
        });
    const auto film = with<&metal_surface_properties::opacity>(dielectric_surface(oxide, metal::sqrt(metal::sqrt(coated.spread))), substrate.surface.opacity);
    const auto zinc = with<&metal_surface_properties::conductor, &metal_surface_properties::edge, &metal_surface_properties::anisotropy>(
        film, float4(metal::saturate(float3(conductor) * coated.tone), 1.0F), edge, slope_moment(anisotropy, 0.0F).x * safe_div(coated.grain, float2(coated.spread)));
    const Dual<2> drained = ripple * ripple_pitch > 0.0F ? along(gradient_noise(branch(growth.seed, ripple_stream)).scaled(1.0F / ripple_pitch)(at) * ripple, at) : Dual<2>();
    return substrate.replaced(phase_mixed(zinc, film, coated.dulled), coated.area, 0U)
        .with<&Surface_state::element>(coated.area.value * coated.largest > 1.0F - coated.area.value ? coated.key : substrate.element)
        .raised(coated.relief + drained * coated.area);
}

#endif
