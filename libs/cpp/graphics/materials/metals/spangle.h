#pragma once

#include "../stage.h"
#include "../structure/crystals.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.1F) material_spangle {
    material_crystals growth;
    material_dendrite dendrite;
    simd_float4 conductor COLOR("Reflectance of the metal at normal incidence, linear Rec.709, and the spread of tone between crystals");
    simd_float4 edge COLOR("Reflectance at 82 degrees");
    simd_float4 oxide COLOR("Color of the film that dulls the metal and its share of a crystal lying steepest");
    simd_float2 roughness MEANING("Roughness of a crystal lying flat and of one standing steepest");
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

    const Spangle coated = grown<2>(growth, at, fabric_setting(growth), Spangle{0.0F, float2(0.0F), 1.0F, 0.0F, 0.0F, 0U}, [&](const Spangle before, const Crystallite crystal, const Dual<2> share) {
        const Dendrite_ridge ridge = ridged(dendrite, growth.phases[crystal.phase], crystal, at);
        const float spread = metal::powr(metal::mix(roughness.x, roughness.y, ridge.upright), 4.0F);
        const Spangle next{ridge.relief, spread * ridge.grain, exponential_draw(conductor.a * metal::rsqrt(crystal.population), crystal.draw.z), spread, oxide.a * ridge.upright, crystal.key};
        const auto shared = [&](const auto old, const auto fresh) { return metal::mix(old, fresh, share.value); };
        return share.value < 1.0F ? Spangle{mix(before.relief, next.relief, share), shared(before.grain, next.grain), shared(before.tone, next.tone), shared(before.spread, next.spread), shared(before.dulled, next.dulled), share.value > 0.5F ? next.key : before.key} : next;
    });
    auto film = dielectric_surface(oxide.rgb, metal::sqrt(metal::sqrt(coated.spread)));
    film.opacity = held.surface.opacity;
    auto zinc = film;
    zinc.conductor = float4(metal::saturate(conductor.rgb * coated.tone), 1.0F);
    zinc.edge = edge.rgb;
    zinc.anisotropy = slope_moment(anisotropy, 0.0F).x * safe_div(coated.grain, float2(coated.spread));
    const Dual<2> drained = along(gradient_noise(branch(growth.seed, ripple_stream)).scaled(1.0F / ripple_pitch)(at) * ripple, at);
    return held.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::element>(phase_mixed(zinc, film, coated.dulled), 0U, held.element ^ coated.key).raised(coated.relief + drained);
}

#endif

// --- [VALUES] --------------------------------------------------------------------------

PRESET material_spangle material_spangle_large = {
    .growth = {.phases = {{.share = 1.0F, .size = 0.020F, .spread = 0.40F, .nucleation = 0.8F, .aspect = {1.0F, 1.0F}, .arms = 6.0F, .lag = 1.1F, .raggedness = 0.10F}}, .count = 1U, .confluent = 1U, .seed = 3U},
    .dendrite = {.ridge = 0.00035F, .relief = 0.03F, .terrace = 0.16F, .groove = 0.000008F, .groove_width = 0.00012F, .wander = 0.5F},
    .conductor = {0.8078F, 0.8441F, 0.8647F, 0.10F}, .edge = {0.7625F, 0.8334F, 0.8964F, 0.0F}, .oxide = {0.40F, 0.43F, 0.45F, 0.55F},
    .roughness = {0.16F, 0.46F}, .anisotropy = 0.6F, .ripple = 0.000012F, .ripple_pitch = 0.03F,
};

PRESET material_spangle material_spangle_regular = {
    .growth = {.phases = {{.share = 1.0F, .size = 0.0075F, .spread = 0.45F, .nucleation = 0.8F, .aspect = {1.0F, 1.0F}, .arms = 6.0F, .lag = 0.9F, .raggedness = 0.16F}}, .count = 1U, .confluent = 1U, .seed = 5U},
    .dendrite = {.ridge = 0.00020F, .relief = 0.03F, .terrace = 0.16F, .groove = 0.000006F, .groove_width = 0.00008F, .wander = 0.5F},
    .conductor = {0.8078F, 0.8441F, 0.8647F, 0.10F}, .edge = {0.7625F, 0.8334F, 0.8964F, 0.0F}, .oxide = {0.40F, 0.43F, 0.45F, 0.55F},
    .roughness = {0.20F, 0.48F}, .anisotropy = 0.55F, .ripple = 0.00001F, .ripple_pitch = 0.025F,
};

PRESET material_spangle material_spangle_minimized = {
    .growth = {.phases = {{.share = 1.0F, .size = 0.0006F, .spread = 0.35F, .nucleation = 0.5F, .aspect = {1.0F, 1.0F}, .raggedness = 0.15F}}, .count = 1U, .confluent = 1U, .seed = 7U},
    .dendrite = {.ridge = 0.00004F, .relief = 0.02F, .terrace = 0.10F, .groove = 0.000002F, .groove_width = 0.00004F},
    .conductor = {0.8078F, 0.8441F, 0.8647F, 0.07F}, .edge = {0.7625F, 0.8334F, 0.8964F, 0.0F}, .oxide = {0.40F, 0.43F, 0.45F, 0.40F},
    .roughness = {0.32F, 0.46F}, .anisotropy = 0.3F, .ripple = 0.000006F, .ripple_pitch = 0.02F,
};
