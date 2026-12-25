#pragma once

#include "../structure/solids.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.05F) material_pearl {
    float weight PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face that keeps its tablets in order, 0 for a body without them");
    float tablet PARAMETER(parameter_unit_micrometer, 0.05F, 2.0F, "Mean thickness of a tablet") USUAL(0.25F, 0.6F);
    float spread PARAMETER(parameter_unit_micrometer, 0.0F, 1.0F, "Deviation of that thickness from place to place") USUAL(0.01F, 0.1F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between places of one color");
    float terrace PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between the growth lines a cut through the tablets shows, 0 for none");
    float step PARAMETER(parameter_unit_micrometer, 0.0F, 1.0F, "Change of thickness across one growth line");
    float ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction of a tablet") USUAL(1.53F, 1.686F);
    float luster PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light a stack of tablets returns at its color");
    float tablets PARAMETER(parameter_unit_one, 1.0F, 1000.0F, "Tablets that reflect in step, more giving narrower and purer colors") USUAL(5.0F, 40.0F);
    float organic PARAMETER(parameter_unit_micrometer, 0.0F, 0.1F, "Thickness of the sheet of protein between tablets") USUAL(0.01F, 0.03F);
    float organic_ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction of that sheet") USUAL(1.4F, 1.6F);
    float mosaic PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness a stack of tilted tablets reflects with") USUAL(0.1F, 0.35F);
    uint32_t seed MEANING("Draw of the shell");
    STAGE
} material_pearl;

typedef struct ROLE(substance, 0.1F) material_translucent {
    material_solid body;
    material_pearl pearl;
    STAGE
} material_translucent;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_pearl::operator()(const Surface_state held) const -> Surface_state {
    constexpr float band = 0.05F;
    const auto grown = [&] {
        const float pixel = held.stock.footprint();
        const Wander flowed = wander(held.stock.point, reach, 0.9F, 1.0F, metal::max(pixel, 0.02F * reach), branch(seed, 1U));
        const float4 standard = flowed.standard();
        const float level = safe_div(flowed.shift.y * reach, terrace);
        const float line = metal::floor(level);
        const float edge = metal::smoothstep(0.0F, 0.25F, level - line);
        const float rate = safe_div(reach * metal::length(float2(flowed.rate[0].y, flowed.rate[1].y)) * pixel, terrace);
        const float seen = terrace > 0.0F ? noise_visibility(rate) : 0.0F;
        const auto terraced = [&](const float index) { return drawn(int4(int(index), 0, 0, 8), seed).x - 0.5F; };
        auto surface = held.surface;
        const float ordered = weight * metal::saturate(1.0F + 0.25F * standard.z);
        surface.film_weight = ordered;
        surface.film_thickness = tablet + spread * standard.x + seen * step * metal::mix(terraced(line), terraced(line + 1.0F), edge);
        surface.film_ior = ior;
        const float path = 2.0F * (ior * surface.film_thickness + organic_ior * organic);
        const float3 half_turns = path / channel_wavelengths;
        const float3 detuning = metal::sin(M_PI_F * (half_turns - metal::rint(half_turns)));
        const float coupling = 2.0F * metal::abs((ior - organic_ior) / (ior + organic_ior) * metal::sin(math_tau * organic_ior * organic / channel_wavelengths.g));
        const float3 width = coupling + 1.0F / tablets + M_PI_F * band * half_turns;
        const float3 returned = width * width / (width * width + detuning * detuning);
        const float strongest = metal::max3(returned.x, returned.y, returned.z);
        auto stack = surface;
        stack.conductor = float4(returned / strongest, 1.0F);
        stack.edge = float3(1.0F);
        stack.roughness = metal::max(held.surface.roughness, mosaic);
        stack.film_weight = 0.0F;
        return held.with<&Surface_state::surface>(phase_mixed(surface, stack, luster * ordered * strongest));
    };
    return weight > 0.0F ? grown() : held;
}

inline auto material_translucent::operator()(const Surface_state held) const -> Surface_state { return Formed<material_translucent, &material_translucent::body, &material_translucent::pearl>{*this}(held); }

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_face material_face_poured = {.swell = {7.0e-4F, 0.045F}, .roughness = 0.3F};
PRESET material_face material_face_buffed = {.swell = {1.0e-4F, 0.03F}, .roughness = 0.12F};

PRESET material_pearl material_pearl_akoya = {.weight = 0.9F, .tablet = 0.37F, .spread = 0.03F, .reach = 0.01F, .step = 0.02F, .ior = 1.65F, .luster = 0.3F, .tablets = 12.0F, .organic = 0.02F, .organic_ior = 1.43F, .mosaic = 0.2F};
PRESET material_pearl material_pearl_abalone = {.weight = 0.95F, .tablet = 0.42F, .spread = 0.09F, .reach = 0.022F, .terrace = 0.0011F, .step = 0.045F, .ior = 1.65F, .luster = 0.7F, .tablets = 24.0F, .organic = 0.02F, .organic_ior = 1.43F, .mosaic = 0.16F};

PRESET material_translucent material_translucent_beeswax = {.body = {
    .matrix = {.absorption = {4.5F, 48.0F, 640.0F}, .scattering = {900.0F, 1000.0F, 1150.0F}, .ior = 1.443F},
    .zoning = {.second = {.absorption = {11.0F, 95.0F, 900.0F}, .scattering = {1100.0F, 1200.0F, 1300.0F}, .ior = 1.443F}, .share = 0.45F, .clouding = 1.0F, .cloud = 0.05F, .hurst = 0.5F},
    .faces = {material_face_poured, material_face_poured},
    .thickness = 0.03F
}};

PRESET material_translucent material_translucent_paraffin = {.body = {
    .matrix = {.absorption = {0.5F, 0.7F, 1.2F}, .scattering = {380.0F, 430.0F, 500.0F}, .ior = 1.43F},
    .zoning = {.second = {.absorption = {0.5F, 0.7F, 1.2F}, .scattering = {1500.0F, 1600.0F, 1750.0F}, .ior = 1.43F}, .share = 0.67F, .clouding = 1.8F, .cloud = 0.012F, .hurst = 0.35F},
    .inclusions = {{.content = 6.0e-4F, .diameter = 7.0e-4F, .spread = 1.0F, .depth = {0.0F, 0.1F}}},
    .faces = {material_face_poured, material_face_poured},
    .thickness = 0.03F
}};

PRESET material_translucent material_translucent_soap = {.body = {
    .matrix = {.absorption = {2.0F, 9.0F, 30.0F}, .scattering = {24.0F, 26.0F, 29.0F}, .ior = 1.47F},
    .zoning = {.second = {.absorption = {2.5F, 7.0F, 18.0F}, .scattering = {500.0F, 540.0F, 600.0F}, .ior = 1.47F}, .share = 0.5F, .clouding = 2.4F, .cloud = 0.01F, .stretch = 2.0F, .hurst = 0.6F},
    .inclusions = {{.content = 0.0014F, .diameter = 5.0e-4F, .spread = 1.3F, .depth = {0.05F, 0.6F}, .clustering = 1.2F, .cluster = 0.02F}},
    .faces = {material_face_poured, material_face_poured},
    .thickness = 0.026F
}};

PRESET material_translucent material_translucent_jade = {.body = {
    .matrix = {.absorption = {48.0F, 14.0F, 34.0F}, .scattering = {420.0F, 480.0F, 540.0F}, .ior = 1.62F},
    .zoning = {.layers = {.folds = {{.amplitude = 0.006F, .wavelength = 0.06F, .hinge = 0.1F, .persistence = 0.03F, .roughness = 0.5F, .octaves = 3U}}, .beds = {.contrast = {1.1F, 0.0F, 0.0F, 0.0F}, .coherence = {0.4F, 0.0F, 0.0F, 0.0F}, .thickness = 0.003F, .variation = 0.8F, .correlation = 0.3F, .extent = 15.0F, .pinching = 1.4F, .gradation = 0.8F, .doublings = 4U}, .inclination = 1.2F, .azimuth = 0.7F}, .second = {.absorption = {330.0F, 62.0F, 300.0F}, .scattering = {380.0F, 430.0F, 480.0F}, .ior = 1.62F}, .share = 1.2F, .clouding = 1.5F, .cloud = 0.011F, .stretch = 1.5F, .hurst = 0.5F},
    .inclusions = {{.color = {0.62F, 0.66F, 0.58F, 1.0F}, .content = 0.0076F, .diameter = 9.0e-4F, .spread = 1.2F, .elongation = 1.0F, .direction = 0.7F, .disorder = 0.8F, .depth = {0.0F, 0.08F}, .clustering = 1.6F, .cluster = 0.02F, .raggedness = 0.35F}, {.color = {0.03F, 0.035F, 0.03F, 1.0F}, .content = 0.0011F, .diameter = 6.0e-4F, .spread = 1.0F, .elongation = 0.6F, .disorder = 3.1416F, .depth = {0.0F, 0.06F}, .clustering = 2.0F, .cluster = 0.03F, .raggedness = 0.3F, .seed = 1U}},
    .faces = {material_face_buffed, material_face_buffed},
    .thickness = 0.014F
}};

PRESET material_translucent material_translucent_alabaster = {.body = {
    .matrix = {.absorption = {0.16F, 0.34F, 1.36F}, .scattering = {260.0F, 290.0F, 330.0F}, .ior = 1.523F},
    .zoning = {.layers = {.folds = {{.amplitude = 0.012F, .wavelength = 0.14F, .hinge = 0.2F, .persistence = 0.06F, .roughness = 0.55F, .octaves = 4U}}, .beds = {.contrast = {2.0F, 0.0F, 0.0F, 0.0F}, .coherence = {0.3F, 0.0F, 0.0F, 0.0F}, .thickness = 0.004F, .variation = 1.1F, .correlation = 0.35F, .extent = 30.0F, .pinching = 1.4F, .gradation = 0.6F, .doublings = 4U}, .inclination = 1.4F, .azimuth = 0.4F}, .second = {.absorption = {30.0F, 72.0F, 170.0F}, .scattering = {520.0F, 560.0F, 620.0F}, .ior = 1.523F}, .share = 0.5F, .clouding = 1.8F, .cloud = 0.008F, .stretch = 4.0F, .hurst = 0.35F},
    .clefts = {{.cracks = {.walls = {.amplitude = 0.004F, .reach = 0.05F, .hurst = 0.8F, .ductility = 0.6F}, .spacing = {0.07F, 0.12F, 0.05F}, .orientation = {0.4F, 0.7F, 0.0F}, .turn = 0.5F, .spread = 0.9F, .bend = 0.4F, .share = 0.16F, .aperture = 1.0e-4F, .aperture_spread = 0.7F, .scaling = 0.5F, .sheets = 2U, .ratio = 0.5F, .taper = 0.5F, .segment = 1.0F}, .depth = 0.003F, .air = 0.12F, .hackle = 0.001F, .contrast = 1.2F}},
    .faces = {material_face_buffed, material_face_buffed},
    .thickness = 0.018F
}};

PRESET material_translucent material_translucent_amber = {.body = {
    .matrix = {.absorption = {7.0F, 48.0F, 240.0F}, .scattering = {1.5F, 1.7F, 2.0F}, .ior = 1.54F, .dispersion = 0.018F},
    .zoning = {.layers = {.folds = {{.amplitude = 0.004F, .wavelength = 0.05F, .hinge = 0.06F, .persistence = 0.02F, .roughness = 0.5F, .octaves = 3U}}, .beds = {.contrast = {1.4F, 0.0F, 0.0F, 0.0F}, .coherence = {0.3F, 0.0F, 0.0F, 0.0F}, .thickness = 0.004F, .variation = 0.9F, .correlation = 0.3F, .extent = 15.0F, .pinching = 1.2F, .gradation = 0.9F, .doublings = 3U}, .inclination = 1.1F, .azimuth = 1.9F}, .second = {.absorption = {26.0F, 130.0F, 420.0F}, .scattering = {60.0F, 75.0F, 95.0F}, .ior = 1.54F, .dispersion = 0.018F}, .share = 0.67F, .clouding = 1.8F, .cloud = 0.01F, .stretch = 1.0F, .hurst = 0.7F},
    .inclusions = {{.content = 0.0036F, .diameter = 8.0e-4F, .spread = 1.5F, .depth = {0.05F, 0.9F}, .elongation = 0.3F, .disorder = 3.1416F, .clustering = 1.8F, .cluster = 0.015F}, {.color = {0.045F, 0.018F, 0.006F, 1.0F}, .content = 0.0024F, .diameter = 8.0e-4F, .spread = 1.6F, .elongation = 1.4F, .disorder = 3.1416F, .depth = {0.1F, 0.8F}, .clustering = 2.0F, .cluster = 0.02F, .raggedness = 0.4F, .seed = 1U}},
    .clefts = {{.cracks = {.walls = {.amplitude = 0.0015F, .reach = 0.02F, .hurst = 0.9F, .ductility = 1.0F}, .spacing = {0.012F, 0.02F, 0.012F}, .orientation = {0.9F, 0.95F, 0.0F}, .turn = 0.7F, .spread = 1.0F, .bend = 0.6F, .share = 0.16F, .aperture = 1.0e-5F, .aperture_spread = 0.4F, .scaling = 0.5F, .sheets = 1U, .ratio = 0.5F, .taper = 0.5F, .segment = 1.0F}, .depth = 0.009F, .air = 0.22F, .hackle = 8.0e-4F, .contrast = 1.0F}},
    .faces = {material_face_poured, material_face_poured},
    .cords = {1.2e-4F, 0.01F},
    .thickness = 0.012F
}};

PRESET material_translucent material_translucent_bone = {.body = {
    .matrix = {.absorption = {0.84F, 0.93F, 4.65F}, .scattering = {820.0F, 900.0F, 1050.0F}, .ior = 1.555F},
    .zoning = {.layers = {.beds = {.contrast = {0.7F, 0.0F, 0.0F, 0.0F}, .thickness = 9.0e-4F, .variation = 0.8F, .correlation = 0.3F, .extent = 50.0F, .pinching = 1.2F, .gradation = 0.6F, .doublings = 3U}, .inclination = 1.5F}, .second = {.absorption = {22.0F, 62.0F, 190.0F}, .scattering = {700.0F, 780.0F, 900.0F}, .ior = 1.555F}, .share = 0.46F, .clouding = 1.3F, .cloud = 0.0022F, .stretch = 8.0F, .hurst = 0.4F},
    .inclusions = {{.color = {0.16F, 0.09F, 0.045F, 1.0F}, .content = 0.026F, .diameter = 1.1e-4F, .spread = 0.8F, .elongation = 6.0F, .direction = 1.5708F, .disorder = 0.12F, .depth = {0.0F, 0.02F}, .clustering = 1.2F, .cluster = 0.01F, .raggedness = 0.15F}, {.color = {0.10F, 0.05F, 0.03F, 1.0F}, .content = 0.013F, .diameter = 4.0e-4F, .spread = 0.8F, .elongation = 1.2F, .direction = 1.5708F, .disorder = 0.3F, .depth = {0.0F, 0.03F}, .clustering = 2.2F, .cluster = 0.02F, .raggedness = 0.2F, .seed = 1U}},
    .faces = {{.swell = {4.0e-4F, 0.03F}, .roughness = 0.36F}, {.swell = {4.0e-4F, 0.03F}, .roughness = 0.36F}},
    .thickness = 0.008F
}};

PRESET material_translucent material_translucent_horn = {.body = {
    .matrix = {.absorption = {18.0F, 55.0F, 170.0F}, .scattering = {210.0F, 240.0F, 280.0F}, .ior = 1.55F},
    .zoning = {.layers = {.folds = {{.amplitude = 0.003F, .wavelength = 0.12F, .hinge = 0.1F, .persistence = 0.02F, .roughness = 0.4F, .octaves = 3U}}, .beds = {.contrast = {2.2F, 0.0F, 0.0F, 0.0F}, .coherence = {0.45F, 0.0F, 0.0F, 0.0F}, .thickness = 7.0e-4F, .variation = 0.9F, .correlation = 0.4F, .extent = 90.0F, .pinching = 1.3F, .gradation = 0.5F, .doublings = 6U}, .inclination = 1.45F, .azimuth = 0.08F}, .second = {.absorption = {620.0F, 1000.0F, 1600.0F}, .scattering = {260.0F, 300.0F, 340.0F}, .ior = 1.55F}, .share = 1.7F, .clouding = 2.4F, .cloud = 0.0043F, .stretch = 13.0F, .hurst = 0.3F},
    .faces = {material_face_buffed, material_face_buffed},
    .thickness = 0.004F
}};

PRESET material_translucent material_translucent_nacre = {.body = {
    .matrix = {.absorption = {3.0F, 4.5F, 8.0F}, .scattering = {1500.0F, 1600.0F, 1750.0F}, .ior = 1.63F},
    .zoning = {.second = {.absorption = {26.0F, 34.0F, 48.0F}, .scattering = {900.0F, 980.0F, 1100.0F}, .ior = 1.63F}, .share = 0.38F, .clouding = 1.6F, .cloud = 0.02F, .hurst = 0.6F},
    .faces = {{.swell = {0.0011F, 0.016F}, .roughness = 0.12F}, {.swell = {0.0011F, 0.016F}, .roughness = 0.12F}},
    .thickness = 0.003F
}, .pearl = material_pearl_abalone};

PRESET material_translucent material_translucent_honey = {.body = {
    .matrix = {.absorption = {11.0F, 62.0F, 290.0F}, .scattering = {2.5F, 3.0F, 3.6F}, .ior = 1.49F, .dispersion = 0.017F},
    .inclusions = {{.content = 0.0013F, .diameter = 8.0e-4F, .spread = 1.5F, .depth = {0.0F, 0.5F}, .clustering = 1.2F, .cluster = 0.02F}},
    .faces = {{.swell = {2.0e-4F, 0.06F}}, {.swell = {2.0e-4F, 0.06F}}},
    .cords = {2.0e-4F, 0.012F},
    .thickness = 0.014F
}};

PRESET material_translucent material_translucent_resin = {.body = {
    .matrix = {.absorption = {5.0F, 1.6F, 1.0F}, .scattering = {0.3F, 0.3F, 0.3F}, .ior = 1.55F, .dispersion = 0.028F},
    .zoning = {.second = {.absorption = {95.0F, 20.0F, 6.0F}, .scattering = {190.0F, 190.0F, 190.0F}, .ior = 1.55F, .dispersion = 0.028F}, .share = 3.3F, .clouding = 3.0F, .cloud = 0.045F, .stretch = 1.0F, .hurst = 0.8F},
    .inclusions = {{.content = 0.002F, .diameter = 0.001F, .spread = 1.4F, .depth = {0.02F, 0.6F}, .clustering = 1.4F, .cluster = 0.04F}},
    .faces = {{.swell = {2.0e-4F, 0.09F}, .roughness = 0.02F}, {.swell = {2.0e-4F, 0.09F}}},
    .cords = {1.0e-4F, 0.02F},
    .thickness = 0.025F
}};
