#pragma once

#include "../structure/crystals.h"
#include "finishes.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_grains {
    material_crystal_phase crystal MEANING("Size, spread and outline of a grain");
    float slope PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Steepest slope a bared grain weathers or etches to, telling grains apart by the light they catch") USUAL(0.02F, 0.2F);
    float twinning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the grains crossed by annealing twins");
    float twin PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Mean width of a twin over that of its grain") USUAL(0.1F, 0.5F);
    uint32_t seed MEANING("Draw of the ingot");
    STAGE
} material_grains;

typedef struct material_tarnish {
    simd_float4 color MEANING("Share of the light each channel keeps after a pass in and out of the film at its depth, linear Rec.709");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.000001F, "Thickness at which the film reaches that color");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.000001F, "Mean thickness grown in air, 0 leaving the metal bright") USUAL(0.0F, 0.00000003F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Halvings and doublings of the thickness between patches") USUAL(0.0F, 0.8F);
    float size PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Distance between patches") USUAL(0.03F, 0.5F);
    float rubbed PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth over which the film halves toward the crests hands and cloths reach, 0 wearing it evenly") USUAL(0.0F, 0.001F);
    uint32_t seed MEANING("Draw of the patches");
    STAGE
} material_tarnish;

typedef struct material_alloy {
    simd_float4 conductor MEANING("Reflectance at normal incidence, linear Rec.709, a saturated metal passing 1 in a channel");
    simd_float4 edge MEANING("Reflectance at 82 degrees over what Schlick's curve gives, linear Rec.709");
    material_grains grains MEANING("Crystals of the ingot, seen where the finish bares them");
    material_tarnish tarnish MEANING("Film the alloy grows indoors");
    STAGE
} material_alloy;

typedef struct material_metal {
    material_alloy alloy;
    material_finish finish;
    STAGE
} material_metal;

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_alloy material_alloy_aluminum = {.conductor = {0.906F, 0.916F, 0.923F, 1.0F}, .edge = {0.888F, 0.918F, 0.947F, 1.0F},
    .grains = {.crystal = {.share = 1.0F, .size = 1.0e-4F, .spread = 0.35F, .nucleation = 0.3F, .aspect = {1.0F, 1.0F}, .raggedness = 0.15F}, .slope = 0.08F, .seed = 1U}};

PRESET material_alloy material_alloy_brass = {.conductor = {0.910F, 0.778F, 0.423F, 1.0F}, .edge = {0.952F, 0.979F, 1.021F, 1.0F},
    .grains = {.crystal = {.share = 1.0F, .size = 7.0e-5F, .spread = 0.35F, .nucleation = 0.3F, .aspect = {1.0F, 1.0F}, .raggedness = 0.15F}, .slope = 0.12F, .twinning = 0.6F, .twin = 0.4F, .seed = 2U},
    .tarnish = {.color = {0.375F, 0.236F, 0.109F, 1.0F}, .depth = 2.0e-8F, .thickness = 1.6e-9F, .spread = 0.24F, .size = 0.12F, .rubbed = 8.0e-4F, .seed = 2U}};

PRESET material_alloy material_alloy_bronze = {.conductor = {0.967F, 0.691F, 0.492F, 1.0F}, .edge = {0.971F, 0.994F, 1.019F, 1.0F},
    .grains = {.crystal = {.share = 1.0F, .size = 0.0012F, .spread = 0.45F, .nucleation = 0.3F, .aspect = {1.0F, 1.0F}, .raggedness = 0.15F}, .slope = 0.1F, .seed = 3U},
    .tarnish = {.color = {0.375F, 0.236F, 0.109F, 1.0F}, .depth = 2.0e-8F, .thickness = 8.4e-9F, .spread = 0.4F, .size = 0.08F, .rubbed = 5.0e-4F, .seed = 3U}};

PRESET material_alloy material_alloy_carbon_steel = {.conductor = {0.530F, 0.513F, 0.494F, 1.0F}, .edge = {0.765F, 0.767F, 0.802F, 1.0F},
    .grains = {.crystal = {.share = 1.0F, .size = 2.5e-5F, .spread = 0.35F, .nucleation = 0.3F, .aspect = {1.0F, 1.0F}, .raggedness = 0.15F}, .slope = 0.1F, .seed = 4U}};

PRESET material_alloy material_alloy_chromium = {.conductor = {0.550F, 0.556F, 0.554F, 1.0F}, .edge = {0.741F, 0.749F, 0.814F, 1.0F},
    .grains = {.crystal = {.share = 1.0F, .size = 1.0e-6F, .spread = 0.3F, .nucleation = 0.3F, .aspect = {1.0F, 1.0F}, .raggedness = 0.15F}, .slope = 0.02F, .seed = 5U}};

PRESET material_alloy material_alloy_copper = {.conductor = {1.030F, 0.646F, 0.520F, 1.0F}, .edge = {0.999F, 0.963F, 0.960F, 1.0F},
    .grains = {.crystal = {.share = 1.0F, .size = 5.0e-5F, .spread = 0.35F, .nucleation = 0.3F, .aspect = {1.0F, 1.0F}, .raggedness = 0.15F}, .slope = 0.12F, .twinning = 0.6F, .twin = 0.4F, .seed = 6U},
    .tarnish = {.color = {0.375F, 0.236F, 0.109F, 1.0F}, .depth = 2.0e-8F, .thickness = 4.4e-9F, .spread = 0.24F, .size = 0.12F, .rubbed = 8.0e-4F, .seed = 6U}};

PRESET material_alloy material_alloy_gold = {.conductor = {1.053F, 0.784F, 0.343F, 1.0F}, .edge = {0.972F, 1.004F, 0.966F, 1.0F},
    .grains = {.crystal = {.share = 1.0F, .size = 5.0e-5F, .spread = 0.35F, .nucleation = 0.3F, .aspect = {1.0F, 1.0F}, .raggedness = 0.15F}, .slope = 0.06F, .twinning = 0.5F, .twin = 0.4F, .seed = 7U}};

PRESET material_alloy material_alloy_iron = {.conductor = {0.530F, 0.513F, 0.494F, 1.0F}, .edge = {0.765F, 0.767F, 0.802F, 1.0F},
    .grains = {.crystal = {.share = 1.0F, .size = 1.0e-4F, .spread = 0.4F, .nucleation = 0.3F, .aspect = {1.0F, 1.0F}, .raggedness = 0.15F}, .slope = 0.12F, .seed = 8U}};

PRESET material_alloy material_alloy_nickel = {.conductor = {0.697F, 0.640F, 0.563F, 1.0F}, .edge = {0.815F, 0.834F, 0.871F, 1.0F},
    .grains = {.crystal = {.share = 1.0F, .size = 4.0e-5F, .spread = 0.35F, .nucleation = 0.3F, .aspect = {1.0F, 1.0F}, .raggedness = 0.15F}, .slope = 0.08F, .twinning = 0.4F, .twin = 0.4F, .seed = 9U}};

PRESET material_alloy material_alloy_silver = {.conductor = {0.990F, 0.988F, 0.979F, 1.0F}, .edge = {0.994F, 0.996F, 0.999F, 1.0F},
    .grains = {.crystal = {.share = 1.0F, .size = 6.0e-5F, .spread = 0.35F, .nucleation = 0.3F, .aspect = {1.0F, 1.0F}, .raggedness = 0.15F}, .slope = 0.06F, .twinning = 0.5F, .twin = 0.4F, .seed = 10U}};

PRESET material_alloy material_alloy_stainless_steel = {.conductor = {0.669F, 0.639F, 0.598F, 1.0F}, .edge = {0.789F, 0.823F, 0.870F, 1.0F},
    .grains = {.crystal = {.share = 1.0F, .size = 4.0e-5F, .spread = 0.35F, .nucleation = 0.3F, .aspect = {1.0F, 1.0F}, .raggedness = 0.15F}, .slope = 0.05F, .twinning = 0.4F, .twin = 0.4F, .seed = 11U}};

PRESET material_alloy material_alloy_titanium = {.conductor = {0.619F, 0.579F, 0.543F, 1.0F}, .edge = {0.769F, 0.791F, 0.821F, 1.0F},
    .grains = {.crystal = {.share = 1.0F, .size = 3.0e-5F, .spread = 0.35F, .nucleation = 0.3F, .aspect = {1.0F, 1.0F}, .raggedness = 0.15F}, .slope = 0.1F, .seed = 12U}};

PRESET material_alloy material_alloy_zinc = {.conductor = {0.808F, 0.844F, 0.865F, 1.0F}, .edge = {0.763F, 0.833F, 0.896F, 1.0F},
    .grains = {.crystal = {.share = 1.0F, .size = 0.008F, .spread = 0.45F, .nucleation = 0.3F, .aspect = {1.0F, 1.0F}, .raggedness = 0.15F}, .slope = 0.05F, .seed = 13U}};

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_grains::operator()(const Surface_state held) const -> Surface_state {
    const material_crystals ingot{.phases = {crystal}, .count = 1U, .confluent = 1U, .seed = seed};
    const Surface_location at = held.stock;
    const float2 step(metal::length(at.dx), metal::length(at.dy));
    const auto bared = [&](const Tooled_relief sum, const Crystallite grain, const Dual<2> share) {
        const float4 draw = unit_draws(pcg(uint4(grain.key, 0U, 0U, 0U)));
        const Lamella band = grain.lamella(float3(bearing(M_PI_F * draw.x), 0.0F) * grain.frame, crystal.size * twin, 1.0F, 0.0F, at);
        const float side = draw.w < twinning && (band.index & 1) != 0 ? 1.0F - 2.0F * band.resolved : 1.0F;
        const float3 tilt(slope * side * metal::sqrt(draw.y) * bearing(math_tau * draw.z) * metal::rsqrt(grain.population), 0.0F);
        const float lost = 0.25F * slope * slope * (1.0F - 1.0F / grain.population) * share.value;
        return sum + Tooled_relief{Dual<2>(metal::dot(grain.frame * grain.local, tilt), at.differential(tilt)) * share.value, float3(step * step * lost, 0.0F)};
    };
    const auto weathered = [&] { return grown<2>(ingot, at, Crystal_setting{float3(0.0F, 0.0F, 1.0F), 0.0F}, Tooled_relief{0.0F, float3(0.0F)}, bared); };
    const Tooled_relief facets = slope > 0.0F ? weathered() : Tooled_relief{0.0F, float3(0.0F)};
    return held.with<&Surface_state::surface>(roughened(held.surface, facets.spread, at)).raised(facets.height);
}

inline auto material_tarnish::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint octaves = 4U;
    const float pixel = held.stock.footprint() / size;
    const auto grown_unevenly = [&] {
        return fold(Steps<octaves>(), 0.0F, [&](const uint octave, const float sum) {
            const float frequency = metal::exp2(float(octave));
            return sum + gradient_noise(held.stock.point.xy * (frequency / size), branch(seed, octave)) * noise_visibility(pixel * frequency) * metal::rsqrt(frequency);
        });
    };
    const float sheltered = rubbed > 0.0F ? metal::clamp(-held.height.value / rubbed, -1.0F, 1.0F) : 0.0F;
    const float film = thickness > 0.0F ? thickness * metal::exp2(spread * grown_unevenly() + sheltered) : 0.0F;
    auto surface = held.surface;
    surface.conductor.rgb *= film > 0.0F ? metal::powr(color.rgb, film / depth) : 1.0F;
    return held.with<&Surface_state::surface, &Surface_state::oxide>(surface, held.oxide + film);
}

inline auto material_alloy::operator()(const Surface_state held) const -> Surface_state {
    auto surface = held.surface;
    surface.conductor = float4(conductor.rgb, 1.0F);
    surface.edge = edge.rgb;
    return held.replaced(surface, 1.0F, held.constituent);
}

inline auto material_metal::operator()(const Surface_state held) const -> Surface_state {
    material_grains bared = alloy.grains;
    bared.slope *= finish.etch;
    return held >> alloy >> finish >> bared >> alloy.tarnish;
}

#endif
