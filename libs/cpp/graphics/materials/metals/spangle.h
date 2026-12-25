#pragma once

#include "../stage.h"
#include "../structure/crystals.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.1F) material_spangle {
    material_crystal_phase habit MEANING("Size, spread and arms of a crystal");
    material_crystals growth;
    material_dendrite dendrite;
    packed_float3 conductor COLOR("Reflectance of the metal at normal incidence, linear Rec.709");
    float toning PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Spread of the logarithm of that reflectance between crystals") USUAL(0.0F, 0.2F);
    packed_float3 edge COLOR("Reflectance at 82 degrees over what Schlick's curve gives, linear Rec.709");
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

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_spangle::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint ripple_stream = 32U;
    const Surface_location at = held.stock;

    struct Spangle {
        Dual<2> relief;
        float2 grain;
        float tone;
        float spread;
        float dulled;
        uint key;
    };

    const Spangle coated = grown<2, 1U>(growth, [&](const uint) { return habit; }, at, fabric_setting(growth), Spangle{0.0F, float2(0.0F), 1.0F, 0.0F, 0.0F, 0U}, [&](const Spangle before, const Crystallite crystal, const Dual<2> share) {
        const Dendrite_ridge ridge = ridged(dendrite, habit, crystal, at);
        const float spread = metal::powr(metal::mix(flat_roughness, upright_roughness, ridge.upright), 4.0F);
        const Spangle next{ridge.relief, spread * ridge.grain, exponential_draw(toning * metal::rsqrt(crystal.population), crystal.draw.z), spread, dulled * ridge.upright, crystal.key};
        const auto shared = [&](const auto old, const auto fresh) { return metal::mix(old, fresh, share.value); };
        return share.value < 1.0F ? Spangle{mix(before.relief, next.relief, share), shared(before.grain, next.grain), shared(before.tone, next.tone), shared(before.spread, next.spread), shared(before.dulled, next.dulled), share.value > 0.5F ? next.key : before.key} : next;
    });
    const auto film = with<&metal_surface_properties::opacity>(dielectric_surface(oxide, metal::sqrt(metal::sqrt(coated.spread))), held.surface.opacity);
    const auto zinc = with<&metal_surface_properties::conductor, &metal_surface_properties::edge, &metal_surface_properties::anisotropy>(
        film, float4(metal::saturate(float3(conductor) * coated.tone), 1.0F), edge, slope_moment(anisotropy, 0.0F).x * safe_div(coated.grain, float2(coated.spread)));
    const Dual<2> drained = along(gradient_noise(branch(growth.seed, ripple_stream)).scaled(1.0F / ripple_pitch)(at) * ripple, at);
    return held.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::element>(phase_mixed(zinc, film, coated.dulled), 0U, held.element ^ coated.key).raised(coated.relief + drained);
}

#endif

// --- [VALUES] --------------------------------------------------------------------------

PRESET material_spangle material_spangle_large = {
    .habit = {.share = 1.0F, .size = 0.020F, .spread = 0.40F, .nucleation = 0.8F, .width = 1.0F, .thickness = 1.0F, .arms = 6.0F, .lag = 1.1F, .raggedness = 0.10F}, .growth = {.confluent = 1U, .seed = 3U},
    .dendrite = {.ridge = 0.00035F, .relief = 0.03F, .terrace = 0.16F, .groove = 0.000008F, .groove_width = 0.00012F, .wander = 0.5F},
    .conductor = {0.8078F, 0.8441F, 0.8647F}, .toning = 0.10F, .edge = {0.7625F, 0.8334F, 0.8964F}, .dulled = 0.55F, .oxide = {0.40F, 0.43F, 0.45F},
    .flat_roughness = 0.16F, .upright_roughness = 0.46F, .anisotropy = 0.6F, .ripple = 0.000012F, .ripple_pitch = 0.03F,
};

PRESET material_spangle material_spangle_regular = {
    .habit = {.share = 1.0F, .size = 0.0075F, .spread = 0.45F, .nucleation = 0.8F, .width = 1.0F, .thickness = 1.0F, .arms = 6.0F, .lag = 0.9F, .raggedness = 0.16F}, .growth = {.confluent = 1U, .seed = 5U},
    .dendrite = {.ridge = 0.00020F, .relief = 0.03F, .terrace = 0.16F, .groove = 0.000006F, .groove_width = 0.00008F, .wander = 0.5F},
    .conductor = {0.8078F, 0.8441F, 0.8647F}, .toning = 0.10F, .edge = {0.7625F, 0.8334F, 0.8964F}, .dulled = 0.55F, .oxide = {0.40F, 0.43F, 0.45F},
    .flat_roughness = 0.20F, .upright_roughness = 0.48F, .anisotropy = 0.55F, .ripple = 0.00001F, .ripple_pitch = 0.025F,
};

PRESET material_spangle material_spangle_minimized = {
    .habit = {.share = 1.0F, .size = 0.0006F, .spread = 0.35F, .nucleation = 0.5F, .width = 1.0F, .thickness = 1.0F, .raggedness = 0.15F}, .growth = {.confluent = 1U, .seed = 7U},
    .dendrite = {.ridge = 0.00004F, .relief = 0.02F, .terrace = 0.10F, .groove = 0.000002F, .groove_width = 0.00004F},
    .conductor = {0.8078F, 0.8441F, 0.8647F}, .toning = 0.07F, .edge = {0.7625F, 0.8334F, 0.8964F}, .dulled = 0.40F, .oxide = {0.40F, 0.43F, 0.45F},
    .flat_roughness = 0.32F, .upright_roughness = 0.46F, .anisotropy = 0.3F, .ripple = 0.000006F, .ripple_pitch = 0.02F,
};
