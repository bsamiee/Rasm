#pragma once

#include "../../shading/substances.h"
#include "../structure/crystals.h"
#include "../weathering/growth.h"
#include "../weathering/handling.h"
#include "finishes.h"
#include "../../shading/primitives.h"
#include "../../shading/spectra.h"
#include "../stage.h"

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
    uint32_t seed MEANING("Draw of the patches");
    STAGE
} material_tarnish;

typedef struct ROLE(substance, 0.2F) material_alloy {
    metal_conductor metal MEANING("Measured index and extinction by wavelength");
    material_grains grains MEANING("Crystals of the ingot, seen where the finish bares them");
    material_tarnish tarnish MEANING("Film the alloy grows indoors");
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
        const metal_surface_properties surface = laid(held.surface, matter, {film, 0.0F, {}, 0.0F});
        return held.with<&Surface_state::surface, &Surface_state::oxide>(surface, metal::max(held.oxide, 1.0F - safe_div(surface.conductor.a, held.surface.conductor.a, 1.0F)));
    };
    return thickness > 0.0F ? filmed() : held;
}

inline auto material_alloy::operator()(const Surface_state held) const -> Surface_state {
    const auto surface = with<&metal_surface_properties::conductor, &metal_surface_properties::edge>(held.surface, float4(float3(metal.reflectance), 1.0F), metal.edge);
    return held.replaced(surface, 1.0F, held.constituent);
}

inline auto material_metal::operator()(const Surface_state held) const -> Surface_state {
    material_grains bared = alloy.grains;
    bared.slope *= finish.etch;
    const Surface_state made = held >> alloy >> finish >> bared;
    const Surface_state aired = made >> marks >> alloy.tarnish;
    return prints.share > 0.0F ? aired >> prints : aired;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

#if __STDC_HOSTED__ || defined(__METAL_VERSION__)

// --- [GRAINS]

PRESET material_grains material_grains_annealed = {.crystal = {.share = 1.0F, .size = 5.0e-5F, .spread = 0.35F, .nucleation = 0.3F, .width = 1.0F, .thickness = 1.0F, .raggedness = 0.15F}, .slope = 0.1F, .twinning = 0.6F, .twin = 0.4F, .seed = 1U};
PRESET material_grains material_grains_wrought = {.crystal = {.share = 1.0F, .size = 8.0e-5F, .spread = 0.35F, .nucleation = 0.3F, .width = 1.0F, .thickness = 1.0F, .raggedness = 0.15F}, .slope = 0.1F, .seed = 2U};
PRESET material_grains material_grains_cast = {.crystal = {.share = 1.0F, .size = 0.0012F, .spread = 0.45F, .nucleation = 0.3F, .width = 1.0F, .thickness = 1.0F, .raggedness = 0.3F}, .slope = 0.1F, .seed = 3U};
PRESET material_grains material_grains_plated = {.crystal = {.share = 1.0F, .size = 1.0e-6F, .spread = 0.3F, .width = 1.0F, .thickness = 1.0F}, .slope = 0.02F, .seed = 4U};
PRESET material_grains material_grains_coarse = {.crystal = {.share = 1.0F, .size = 0.008F, .spread = 0.45F, .nucleation = 0.3F, .width = 1.0F, .thickness = 1.0F, .raggedness = 0.2F}, .slope = 0.05F, .seed = 5U};

// --- [TARNISH]

PRESET material_tarnish material_tarnish_fresh = {.matter = material_matter_cuprite, .thickness = 1.2e-9F, .spread = 0.24F, .size = 0.12F, .rubbed = 8.0e-4F, .seed = 1U};
PRESET material_tarnish material_tarnish_handled = {.matter = material_matter_cuprite, .thickness = 2.2e-8F, .spread = 0.5F, .size = 0.09F, .rubbed = 2.0e-4F, .seed = 2U};
PRESET material_tarnish material_tarnish_brass = {.matter = material_matter_brass_oxide, .thickness = 1.6e-9F, .spread = 0.24F, .size = 0.12F, .rubbed = 8.0e-4F, .seed = 3U};
PRESET material_tarnish material_tarnish_aged_brass = {.matter = material_matter_brass_oxide, .thickness = 2.6e-8F, .spread = 0.5F, .size = 0.09F, .rubbed = 2.0e-4F, .seed = 4U};
PRESET material_tarnish material_tarnish_anodic_blue = {.matter = {.fresh = {.color = {0.8F, 0.8F, 0.8F}, .roughness = 0.3F}, .aged = {.color = {0.8F, 0.8F, 0.8F}, .roughness = 0.3F}, .scattering = 100.0F, .ior = 2.35F}, .thickness = 4.6e-8F, .spread = 0.05F, .size = 0.08F, .seed = 6U};
PRESET material_tarnish material_tarnish_silver = {.matter = material_matter_acanthite, .thickness = 1.4e-8F, .spread = 0.7F, .size = 0.07F, .rubbed = 1.5e-4F, .seed = 5U};

PRESET material_tarnish material_tarnish_blued = {.matter = {.fresh = {.color = {0.07F, 0.07F, 0.075F}, .roughness = 0.4F}, .aged = {.color = {0.07F, 0.07F, 0.075F}, .roughness = 0.4F}, .scattering = 200000.0F, .ior = 2.42F}, .thickness = 6.4e-8F, .spread = 0.07F, .size = 0.12F, .seed = 7U};
PRESET material_tarnish material_tarnish_straw = {.matter = {.fresh = {.color = {0.07F, 0.07F, 0.075F}, .roughness = 0.4F}, .aged = {.color = {0.07F, 0.07F, 0.075F}, .roughness = 0.4F}, .scattering = 200000.0F, .ior = 2.42F}, .thickness = 2.6e-8F, .spread = 0.4F, .size = 0.06F, .seed = 8U};

// --- [ALLOYS]

PRESET material_alloy material_alloy_aluminum = {.metal = conductor_aluminium, .grains = material_grains_wrought};
PRESET material_alloy material_alloy_brass = {.metal = conductor_brass_70_30, .grains = material_grains_annealed, .tarnish = material_tarnish_brass};
PRESET material_alloy material_alloy_aged_brass = {.metal = conductor_brass_70_30, .grains = material_grains_annealed, .tarnish = material_tarnish_aged_brass};
PRESET material_alloy material_alloy_bronze = {.metal = conductor_brass_90_10, .grains = material_grains_cast, .tarnish = material_tarnish_handled};
PRESET material_alloy material_alloy_carbon_steel = {.metal = conductor_iron, .grains = material_grains_wrought};
PRESET material_alloy material_alloy_chromium = {.metal = conductor_chromium, .grains = material_grains_plated};
PRESET material_alloy material_alloy_copper = {.metal = conductor_copper, .grains = material_grains_annealed, .tarnish = material_tarnish_fresh};
PRESET material_alloy material_alloy_aged_copper = {.metal = conductor_copper, .grains = material_grains_annealed, .tarnish = material_tarnish_handled};
PRESET material_alloy material_alloy_gold = {.metal = conductor_gold, .grains = material_grains_annealed};
PRESET material_alloy material_alloy_iron = {.metal = conductor_iron, .grains = material_grains_cast};
PRESET material_alloy material_alloy_nickel = {.metal = conductor_nickel, .grains = material_grains_annealed};
PRESET material_alloy material_alloy_silver = {.metal = conductor_silver, .grains = material_grains_annealed};
PRESET material_alloy material_alloy_aged_silver = {.metal = conductor_silver, .grains = material_grains_annealed, .tarnish = material_tarnish_silver};
PRESET material_alloy material_alloy_stainless_steel = {.metal = conductor_austenitic_steel, .grains = material_grains_annealed};
PRESET material_alloy material_alloy_ferritic_steel = {.metal = conductor_ferritic_steel, .grains = material_grains_wrought};
PRESET material_alloy material_alloy_titanium = {.metal = conductor_titanium_evaporated, .grains = material_grains_wrought};
PRESET material_alloy material_alloy_anodized_titanium = {.metal = conductor_titanium_evaporated, .grains = material_grains_wrought, .tarnish = material_tarnish_anodic_blue};
PRESET material_alloy material_alloy_zinc = {.metal = conductor_zinc, .grains = material_grains_coarse};

// --- [HANDLING]

PRESET material_scratches material_scratches_ticks = {.strokes = {.length = 0.005F, .length_spread = 1.0F, .width = 6.0e-5F, .width_spread = 1.2F, .depth = -2.0e-6F, .depth_spread = 1.2F, .curvature_spread = 60.0F, .orientation_spread = 3.1416F, .density = 4.0e-4F, .density_spread = 1.5F, .taper = 0.6F, .displaced = 0.6F, .seed = 1U}};
PRESET material_fingerprints material_fingerprints_carried = {.extent = {0.015F, 0.02F}, .ridge = 0.00048F, .spacing = 0.12F, .share = 0.2F, .direction = 1.5708F, .disorder = 0.6F, .slide = 0.4F, .roughness = 0.34F, .seed = 4U};

// --- [METALS]

#define HANDLED .marks = material_scratches_ticks, .prints = material_fingerprints_carried

PRESET material_metal material_metal_polished_copper = {.alloy = material_alloy_copper, .finish = material_finish_mirror, HANDLED};
PRESET material_metal material_metal_satin_copper = {.alloy = material_alloy_copper, .finish = material_finish_satin, HANDLED};
PRESET material_metal material_metal_crosshatched_copper = {.alloy = material_alloy_copper, .finish = material_finish_crosshatched, HANDLED};
PRESET material_metal material_metal_hammered_copper = {.alloy = material_alloy_aged_copper, .finish = material_finish_hammered};
PRESET material_metal material_metal_polished_brass = {.alloy = material_alloy_brass, .finish = material_finish_mirror, HANDLED};
PRESET material_metal material_metal_radial_brass = {.alloy = material_alloy_brass, .finish = material_finish_radial, HANDLED};
PRESET material_metal material_metal_hammered_brass = {.alloy = material_alloy_aged_brass, .finish = material_finish_hammered};
PRESET material_metal material_metal_satin_bronze = {.alloy = material_alloy_bronze, .finish = material_finish_satin, HANDLED};
PRESET material_metal material_metal_cast_bronze = {.alloy = material_alloy_bronze, .finish = material_finish_cast};
PRESET material_metal material_metal_hairline_steel = {.alloy = material_alloy_stainless_steel, .finish = material_finish_hairline, HANDLED};
PRESET material_metal material_metal_satin_steel = {.alloy = material_alloy_stainless_steel, .finish = material_finish_satin, HANDLED};
PRESET material_metal material_metal_angel_hair_steel = {.alloy = material_alloy_stainless_steel, .finish = material_finish_angel_hair, HANDLED};
PRESET material_metal material_metal_bead_blasted_steel = {.alloy = material_alloy_stainless_steel, .finish = material_finish_bead_blasted, HANDLED};
PRESET material_metal material_metal_grit_blasted_steel = {.alloy = material_alloy_carbon_steel, .finish = material_finish_grit_blasted};
PRESET material_metal material_metal_radial_steel = {.alloy = material_alloy_stainless_steel, .finish = material_finish_radial, HANDLED};
PRESET material_metal material_metal_engine_turned_steel = {.alloy = material_alloy_stainless_steel, .finish = material_finish_engine_turned};
PRESET material_metal material_metal_knurled_steel = {.alloy = material_alloy_carbon_steel, .finish = material_finish_knurled};
PRESET material_metal material_metal_rolled_steel = {.alloy = material_alloy_ferritic_steel, .finish = material_finish_rolled, HANDLED};
PRESET material_metal material_metal_cast_iron = {.alloy = material_alloy_iron, .finish = material_finish_cast};
PRESET material_metal material_metal_milled_aluminum = {.alloy = material_alloy_aluminum, .finish = material_finish_milled};
PRESET material_metal material_metal_turned_aluminum = {.alloy = material_alloy_aluminum, .finish = material_finish_turned};
PRESET material_metal material_metal_rolled_aluminum = {.alloy = material_alloy_aluminum, .finish = material_finish_rolled, HANDLED};
PRESET material_metal material_metal_plated_chromium = {.alloy = material_alloy_chromium, .finish = material_finish_mirror, HANDLED};
PRESET material_metal material_metal_satin_nickel = {.alloy = material_alloy_nickel, .finish = material_finish_satin, HANDLED};
PRESET material_metal material_metal_angel_hair_titanium = {.alloy = material_alloy_titanium, .finish = material_finish_angel_hair, HANDLED};
PRESET material_metal material_metal_anodized_titanium = {.alloy = material_alloy_anodized_titanium, .finish = material_finish_satin, HANDLED};
PRESET material_metal material_metal_polished_gold = {.alloy = material_alloy_gold, .finish = material_finish_mirror};
PRESET material_metal material_metal_satin_silver = {.alloy = material_alloy_silver, .finish = material_finish_satin};
PRESET material_metal material_metal_antique_silver = {.alloy = material_alloy_aged_silver, .finish = material_finish_hammered};
PRESET material_metal material_metal_rolled_zinc = {.alloy = material_alloy_zinc, .finish = material_finish_rolled, HANDLED};

#undef HANDLED

#endif
