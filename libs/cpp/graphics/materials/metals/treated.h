#pragma once

#include "../../shading/primitives.h"
#include "../../shading/substances.h"
#include "../coatings/films.h"
#include "../coatings/strokes.h"
#include "../stage.h"
#include "../structure/strands.h"
#include "alloys.h"
#include "finishes.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 0.3F) material_glow {
    float temperature PARAMETER(parameter_unit_kelvin, 0.0F, 4000.0F, "Temperature where the heat reached, light showing from 800") USUAL(293.0F, 1600.0F);
    float ambient PARAMETER(parameter_unit_kelvin, 0.0F, 4000.0F, "Temperature it falls to far away");
    float origin PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Distance along that direction at which it starts to fall");
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction it falls in");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Distance over which its excess falls by 2.72, 0 for a body heated through") USUAL(0.02F, 0.5F);
    float chill PARAMETER(parameter_unit_kelvin, 0.0F, 2000.0F, "How much cooler a crust of scale, slag or enamel stands than the metal under it") USUAL(0.0F, 250.0F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the excess between places over the excess") USUAL(0.0F, 0.1F);
    float patch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between hot and cool places, 0 for an even heat") USUAL(0.01F, 0.2F);
    uint32_t seed MEANING("Draw of those places");
    STAGE
} material_glow;

typedef struct ROLE(substance, 0.2F) material_treated_metal {
    material_metal metal;
    material_coating coating MEANING("What was grown, fired or sprayed on it: oxide with its dye, enamel, lacquer or mill scale");
    material_strands scores MEANING("Scratches deep enough to cut through that to the metal");
    material_glow glow MEANING("Heat it still holds");
    STAGE
} material_treated_metal;

#ifdef __METAL_VERSION__

#include "../../shading/color.h"
#include "../../shading/gradient_noise.h"
#include "../../shading/spectra.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_glow::operator()(const Surface_state held) const -> Surface_state {
    constexpr float opaque = 100.0F;
    constexpr float dimmest = 500.0F;
    const float beyond = metal::max(plane_axis(held.site, bearing(angle)).value - origin, 0.0F);
    const float place = patch > 0.0F ? unit_fields(held.site, patch, growth_hurst, seed)[0].value : 0.0F;
    const float excess = (temperature - ambient) * metal::exp(-safe_div(beyond, reach)) * metal::max(1.0F + unevenness * place, 0.0F);
    const float hot = ambient + excess - chill * (1.0F - held.surface.conductor.a);
    const auto glowing = [&] {
        const float3 reflected = metal::saturate(metal::mix(held.surface.base.rgb * held.surface.base.a, held.surface.conductor.rgb, held.surface.conductor.a));
        const float3 light = metal::max(observed(visible_light, metal_thermal_emitter{.temperature = hot, .optical_depth = opaque}).light() * (1.0F - reflected), 0.0F) + held.surface.emission.rgb * held.surface.emission.a;
        const float luminance = rec709_luma(light);
        return held.with<&Surface_state::surface>(with<&metal_surface_properties::emission>(held.surface, float4(safe_div(light, float3(luminance), float3(1.0F)), luminance)));
    };
    return hot > dimmest ? glowing() : held;
}

inline auto material_treated_metal::operator()(const Surface_state held) const -> Surface_state {
    const auto ground = [&](const Surface_state at) { return at >> metal; };
    const Surface_state coated = coating.over(held, ground);
    const auto scored = [&] {
        const Strand_sample cut = scores(straight_guide(coated.stock, 0.0F));
        return coated.replaced(ground(held).surface, cut.coverage(), held.constituent).raised(cut.height);
    };
    return (scores.density > 0.0F ? scored() : coated) >> glow;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

#if __STDC_HOSTED__ || defined(__METAL_VERSION__)

// --- [COATINGS]

PRESET material_coating material_coating_anodic_black = {.film = {.colorants = {{.pigment = {.color = {0.003F, 0.003F, 0.0034F}, .scattering = 3500.0F}, .share = 0.15F}}, .thickness = 0.00002F, .leveling = 0.000005F, .cling = 1.0F, .roughness = 0.3F, .ior = 1.65F}, .seed = 81U};
PRESET material_coating material_coating_anodic_red = {.film = {.colorants = {{.pigment = {.color = {0.24F, 0.004F, 0.008F}, .scattering = 4000.0F}, .share = 0.15F}}, .thickness = 0.000015F, .leveling = 0.000005F, .cling = 1.0F, .roughness = 0.28F, .ior = 1.65F}, .seed = 82U};
PRESET material_coating material_coating_anodic_gold = {.film = {.colorants = {{.pigment = {.color = {0.55F, 0.26F, 0.025F}, .scattering = 7000.0F}, .share = 0.15F}}, .thickness = 0.000012F, .leveling = 0.000005F, .cling = 1.0F, .roughness = 0.24F, .ior = 1.65F}, .seed = 83U};
PRESET material_coating material_coating_white_enamel = {
    .film = {.colorants = {{pigment_titanium_white, 0.2F}, {pigment_ivory_black, 0.0008F}}, .thickness = 0.00025F, .leveling = 0.006F, .cling = 0.55F, .unevenness = 0.1F, .reach = 0.05F, .roughness = 0.05F, .haze = 0.12F, .haze_spread = 0.3F, .ior = 1.55F},
    .strokes = {.stipple = {0.004F, 0.004F}, .relief = 0.000004F, .smoothness = 0.8F, .seed = 84U},
    .seed = 84U};
PRESET material_coating material_coating_ground_enamel = {
    .film = {.colorants = {{pigment_ivory_black, 0.2F}, {pigment_phthalo_blue, 0.02F}}, .thickness = 0.00012F, .leveling = 0.004F, .cling = 0.55F, .unevenness = 0.12F, .reach = 0.04F, .roughness = 0.1F, .haze = 0.12F, .haze_spread = 0.3F, .ior = 1.55F}, .seed = 85U};
PRESET material_coating material_coating_mill_scale = {
    .film = {.colorants = {{.pigment = {.color = {0.075F, 0.082F, 0.094F}, .scattering = 500000.0F}, .share = 1.0F}}, .thickness = 0.000014F, .leveling = 0.00002F, .cling = 0.8F, .unevenness = 0.3F, .reach = 0.06F, .roughness = 0.42F, .haze = 0.2F, .haze_spread = 0.35F, .ior = 2.4F},
    .cracks = {.walls = {.amplitude = 0.0004F, .reach = 0.006F, .hurst = 0.7F}, .across = 0.007F, .along = 0.016F, .turn = 0.5F, .spread = 0.8F, .bend = 0.4F, .share = 0.7F, .aperture = 0.00004F, .aperture_spread = 0.6F, .scaling = 0.7F, .zone = 0.12F, .zoning = 1.0F, .divisions = 8U, .division = 0.85F, .curl = 0.00006F, .curl_reach = 0.0015F, .seed = 86U},
    .loss = {.fronts = {.preference = {.edge = 1.5F, .reach = 0.004F, .clustering = 1.3F, .cluster = 0.2F}, .sites = {.spacing = 0.09F, .delay = 5.0F, .speed = 0.009F, .speed_spread = 1.5F, .raggedness = 0.6F, .generations = 5U}, .seed = 87U}, .dose = 1.6F, .breakage = 0.85F, .scatter = 0.003F, .crazing = 0.02F},
    .seed = 86U};
PRESET material_coating material_coating_forge_scale = {
    .film = {.colorants = {{.pigment = {.color = {0.06F, 0.06F, 0.064F}, .scattering = 400000.0F}, .share = 1.0F}}, .thickness = 0.00009F, .leveling = 0.0001F, .cling = 0.7F, .unevenness = 0.45F, .reach = 0.03F, .roughness = 0.6F, .ior = 2.4F},
    .cracks = {.walls = {.amplitude = 0.0008F, .reach = 0.008F, .hurst = 0.7F}, .across = 0.012F, .along = 0.02F, .turn = 0.8F, .spread = 0.8F, .bend = 0.4F, .share = 0.9F, .aperture = 0.0002F, .aperture_spread = 0.7F, .scaling = 0.7F, .divisions = 8U, .division = 0.85F, .curl = 0.0004F, .curl_reach = 0.003F, .seed = 88U},
    .loss = {.fronts = {.preference = {.edge = 1.5F, .reach = 0.005F, .clustering = 1.0F, .cluster = 0.15F}, .sites = {.spacing = 0.05F, .delay = 3.0F, .speed = 0.012F, .speed_spread = 1.5F, .raggedness = 0.6F, .generations = 4U}, .seed = 89U}, .dose = 1.8F, .breakage = 0.9F, .scatter = 0.005F},
    .seed = 88U};

PRESET material_coating material_coating_chipped_red = {
    .film = {.colorants = {{.pigment = {.color = {0.92F, 0.022F, 0.02F}, .scattering = 90000.0F}, .share = 0.4F}}, .thickness = 0.00009F, .leveling = 0.003F, .cling = 0.4F, .unevenness = 0.05F, .reach = 0.1F, .roughness = 0.13F, .haze = 0.2F, .haze_spread = 0.3F, .ior = 1.5F},
    .strokes = material_strokes_spray,
    .cracks = {.walls = {.amplitude = 0.0006F, .reach = 0.006F, .hurst = 0.6F}, .across = 0.006F, .along = 0.012F, .turn = 0.6F, .spread = 0.9F, .bend = 0.3F, .share = 0.0F, .scaling = 0.7F, .divisions = 8U, .division = 0.8F, .seed = 101U},
    .loss = {.fronts = {.preference = {.edge = 2.0F, .reach = 0.004F, .clustering = 1.2F, .cluster = 0.15F}, .sites = {.spacing = 0.09F, .delay = 6.0F, .speed = 0.008F, .speed_spread = 1.5F, .raggedness = 0.8F, .generations = 5U}, .drift = {0.004F, 0.008F}, .seed = 102U}, .dose = 1.5F, .breakage = 0.5F, .scatter = 0.004F},
    .seed = 101U};
PRESET material_coating material_coating_plate_blue = {
    .film = {.colorants = {{pigment_ivory_black, 0.12F}, {pigment_phthalo_blue, 0.05F}, {pigment_titanium_white, 0.012F}}, .thickness = 0.00012F, .leveling = 0.004F, .cling = 0.3F, .unevenness = 0.25F, .reach = 0.8F, .roughness = 0.26F, .haze = 0.4F, .haze_spread = 0.35F, .ior = 1.5F, .chalking = 0.12F},
    .strokes = material_strokes_roller,
    .loss = {.fronts = {.preference = {.edge = 4.0F, .seam = 3.0F, .reach = 0.004F, .clustering = 1.0F, .cluster = 0.6F}, .sites = {.spacing = 0.3F, .delay = 40.0F, .speed = 0.004F, .speed_spread = 1.5F, .raggedness = 0.7F, .generations = 5U}, .seed = 103U}, .dose = 2.0F},
    .seed = 103U};

// --- [SCORES]

PRESET material_strands material_strands_scores = {.length = 0.05F, .length_spread = 1.5F, .width = 0.00025F, .width_spread = 1.5F, .depth = -0.00006F, .depth_spread = 1.0F, .curvature_spread = 12.0F, .orientation_spread = 3.1416F, .density = 0.012F, .density_spread = 2.0F, .taper = 0.6F, .displaced = 0.3F, .effaced = 0.8F, .seed = 104U};
PRESET material_strands material_strands_scuffs = {.length = 0.08F, .length_spread = 1.5F, .width = 0.0002F, .width_spread = 1.0F, .depth = -0.00004F, .depth_spread = 1.0F, .curvature_spread = 4.0F, .orientation_spread = 3.1416F, .density = 0.0015F, .density_spread = 2.0F, .taper = 0.7F, .displaced = 0.3F, .effaced = 0.8F, .seed = 105U};

// --- [HEAT]

PRESET material_glow material_glow_forging = {.temperature = 1330.0F, .ambient = 700.0F, .origin = 0.12F, .reach = 0.18F, .chill = 170.0F, .unevenness = 0.05F, .patch = 0.05F, .seed = 91U};
PRESET material_glow material_glow_cherry = {.temperature = 1050.0F, .ambient = 293.0F, .origin = 0.1F, .reach = 0.25F, .chill = 60.0F, .unevenness = 0.04F, .patch = 0.08F, .seed = 92U};

// --- [METALS]

PRESET material_treated_metal material_treated_metal_anodized_black = {.metal = {.alloy = material_alloy_aluminum, .finish = material_finish_bead_blasted}, .coating = material_coating_anodic_black};
PRESET material_treated_metal material_treated_metal_anodized_red = {.metal = {.alloy = material_alloy_aluminum, .finish = material_finish_satin}, .coating = material_coating_anodic_red};
PRESET material_treated_metal material_treated_metal_anodized_gold = {.metal = {.alloy = material_alloy_aluminum, .finish = material_finish_hairline}, .coating = material_coating_anodic_gold};
PRESET material_treated_metal material_treated_metal_enameled_steel = {.metal = {.alloy = material_alloy_carbon_steel, .finish = material_finish_rolled}, .coating = material_coating_white_enamel};
PRESET material_treated_metal material_treated_metal_hot_rolled_steel = {.metal = {.alloy = material_alloy_carbon_steel, .finish = material_finish_rolled}, .coating = material_coating_mill_scale};
PRESET material_treated_metal material_treated_metal_forged_steel = {.metal = {.alloy = material_alloy_carbon_steel, .finish = material_finish_hammered}, .coating = material_coating_forge_scale};
PRESET material_treated_metal material_treated_metal_forging = {.metal = {.alloy = material_alloy_carbon_steel, .finish = material_finish_hammered}, .coating = material_coating_forge_scale, .glow = material_glow_forging};
PRESET material_treated_metal material_treated_metal_cherry_steel = {.metal = {.alloy = material_alloy_carbon_steel, .finish = material_finish_rolled}, .coating = material_coating_mill_scale, .glow = material_glow_cherry};
PRESET material_treated_metal material_treated_metal_scratched_red = {.metal = {.alloy = material_alloy_carbon_steel, .finish = material_finish_grit_blasted}, .coating = material_coating_chipped_red, .scores = material_strands_scores};
PRESET material_treated_metal material_treated_metal_painted_plate = {.metal = {.alloy = material_alloy_carbon_steel, .finish = material_finish_rolled}, .coating = material_coating_plate_blue, .scores = material_strands_scuffs};

#endif
