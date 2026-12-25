#pragma once

#include "../structure/solids.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.05F) material_pearl {
    float weight PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face that keeps its tablets in order, 0 for a body without them");
    float patches PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of that share from place to place");
    float tablet PARAMETER(parameter_unit_micrometer, 0.05F, 2.0F, "Mean thickness of a tablet") USUAL(0.25F, 0.6F);
    float disorder PARAMETER(parameter_unit_micrometer, 0.0F, 1.0F, "Deviation of thickness from one tablet to the next below it, more giving paler colors") USUAL(0.01F, 0.05F);
    float spread PARAMETER(parameter_unit_micrometer, 0.0F, 1.0F, "Deviation of the mean from place to place") USUAL(0.01F, 0.1F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between places of one color");
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Ragged places at 0, soft ones at 1");
    float terrace PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between the growth lines a cut through the tablets shows, 0 for none");
    float step PARAMETER(parameter_unit_micrometer, 0.0F, 1.0F, "Change of thickness across one growth line");
    float ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction of a tablet") USUAL(1.53F, 1.686F);
    float tablets PARAMETER(parameter_unit_one, 1.0F, 1000.0F, "Tablets light crosses before the body scatters it, more giving a stronger luster") USUAL(20.0F, 300.0F);
    float organic PARAMETER(parameter_unit_micrometer, 0.0F, 0.1F, "Thickness of the sheet of protein between tablets") USUAL(0.01F, 0.03F);
    float organic_ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction of that sheet") USUAL(1.4F, 1.73F);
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

struct Repeated_layers {
    float2 index;
    float2 thickness;
    float disorder;
    float spread;
    float count;

    auto operator()(const float cosine, const Wavelengths at) const -> float4 {
        const float2 axial = metal::sqrt(index * index - (1.0F - cosine * cosine));
        const float4 turns = 2.0F * axial.x / at.length;
        const float4 order = 2.0F * metal::dot(axial, thickness) / at.length;
        const float4 sampled = order * at.spacing / at.length;
        const float4 width = metal::max(metal::sqrt(sampled * sampled + 12.0F * spread * spread * turns * turns), 0x1p-10F);
        const float4 wander = M_PI_F * disorder * turns;
        const float4 kept = (count - 1.0F) / (count + 1.0F) * metal::exp(-2.0F * wander * wander);
        const auto polarized = [&](const float2 admittance) {
            const float4 returned = 0.5F * (admittance.x / admittance.y - admittance.y / admittance.x) * metal::sinpi(2.0F * axial.y * thickness.y / at.length);
            const float4 strength = count * returned * returned * (1.0F - kept * kept);
            const float4 least = strength + (1.0F - kept) * (1.0F - kept);
            const float4 climb = metal::sqrt(1.0F + 4.0F * kept / least);
            const auto gathered = [&](const float4 place) {
                const float4 whole = metal::rint(place);
                return whole + M_1_PI_F * metal::atan2(climb * metal::sinpi(place - whole), metal::cospi(place - whole));
            };
            return strength / (least * climb * width) * (gathered(order + 0.5F * width) - gathered(order - 0.5F * width));
        };
        return 0.5F * (polarized(axial) + polarized(index * index / axial));
    }

    auto color(const float cosine) const -> float3 {
        return metal::saturate(observed(visible_light, illuminant_d65, [&](const Wavelengths at) { return (*this)(cosine, at); }).reflectance());
    }
};

inline auto material_pearl::operator()(const Surface_state held) const -> Surface_state {
    const auto grown = [&] {
        const float pixel = held.stock.footprint();
        const Wander flowed = wander(held.stock.point, reach, hurst, 1.0F, pixel, branch(seed, 1U));
        const float4 standard = flowed.standard();
        const float width = safe_div(reach * metal::length(float2(flowed.rate[0].y, flowed.rate[1].y)) * pixel, terrace);
        const float level = safe_div(flowed.shift.y * reach, terrace) + 0.5F * width;
        const float line = metal::floor(level);
        const float stepped = terrace > 0.0F ? step : 0.0F;
        const float seen = noise_visibility(width);
        const auto terraced = [&](const float index) { return unit_draws(int2(int(index), 0), branch(seed, 2U)).x - 0.5F; };
        const float change = metal::mix(terraced(line - 1.0F), terraced(line), metal::saturate(safe_div(level - line, width, 1.0F)));
        const float hidden = metal::length(float2((1.0F - noise_visibility(pixel / reach)) * spread, (1.0F - seen) * stepped * metal::rsqrt(12.0F)));
        const Repeated_layers stack{float2(ior, organic_ior), float2(metal::max(tablet + spread * standard.x + seen * stepped * change, 0.0F), organic), disorder, hidden, tablets};
        const float3 facing = stack.color(1.0F);
        const float3 tilted = stack.color(conductor_edge_cosine);
        const float strongest = metal::max3(facing.x, facing.y, facing.z);
        const auto lustrous = with<&metal_surface_properties::conductor, &metal_surface_properties::edge, &metal_surface_properties::roughness>(
            held.surface, float4(safe_div(facing, float3(strongest)), 1.0F), safe_div(tilted, float3(metal::max3(tilted.x, tilted.y, tilted.z))), metal::max(held.surface.roughness, mosaic));
        return held.with<&Surface_state::surface>(phase_mixed(held.surface, lustrous, weight * metal::saturate(1.0F + patches * standard.z) * strongest));
    };
    return weight > 0.0F ? grown() : held;
}

inline auto material_translucent::operator()(const Surface_state held) const -> Surface_state { return Formed<material_translucent, &material_translucent::body, &material_translucent::pearl>{*this}(held); }

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_face material_face_poured = {.swell = {7.0e-4F, 0.045F}, .roughness = 0.3F};
PRESET material_face material_face_buffed = {.swell = {1.0e-4F, 0.03F}, .roughness = 0.12F};

PRESET material_pearl material_pearl_akoya = {.weight = 0.9F, .patches = 0.25F, .tablet = 0.34F, .disorder = 0.03F, .spread = 0.03F, .reach = 0.01F, .hurst = 0.9F, .step = 0.02F, .ior = 1.63F, .tablets = 200.0F, .organic = 0.015F, .organic_ior = 1.43F, .mosaic = 0.2F};
PRESET material_pearl material_pearl_abalone = {.weight = 0.95F, .patches = 0.25F, .tablet = 0.385F, .disorder = 0.04F, .spread = 0.05F, .reach = 0.022F, .hurst = 0.9F, .terrace = 0.0011F, .step = 0.045F, .ior = 1.63F, .tablets = 200.0F, .organic = 0.025F, .organic_ior = 1.43F, .mosaic = 0.16F};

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
    .clefts = {{.cracks = {.walls = {.amplitude = 0.004F, .reach = 0.05F, .hurst = 0.8F, .ductility = 0.6F}, .across = 0.07F, .along = 0.12F, .down = 0.05F, .attitude = {.strike = 0.4F, .lean = 0.7F}, .turn = 0.5F, .spread = 0.9F, .bend = 0.4F, .share = 0.16F, .aperture = 1.0e-4F, .aperture_spread = 0.7F, .scaling = 0.5F, .sheets = 2U, .ratio = 0.5F, .taper = 0.5F, .segment = 1.0F}, .depth = 0.003F, .air = 0.12F, .hackle = 0.001F, .contrast = 1.2F}},
    .faces = {material_face_buffed, material_face_buffed},
    .thickness = 0.018F
}};

PRESET material_translucent material_translucent_amber = {.body = {
    .matrix = {.absorption = {7.0F, 48.0F, 240.0F}, .scattering = {1.5F, 1.7F, 2.0F}, .ior = 1.54F, .dispersion = 0.018F},
    .zoning = {.layers = {.folds = {{.amplitude = 0.004F, .wavelength = 0.05F, .hinge = 0.06F, .persistence = 0.02F, .roughness = 0.5F, .octaves = 3U}}, .beds = {.contrast = {1.4F, 0.0F, 0.0F, 0.0F}, .coherence = {0.3F, 0.0F, 0.0F, 0.0F}, .thickness = 0.004F, .variation = 0.9F, .correlation = 0.3F, .extent = 15.0F, .pinching = 1.2F, .gradation = 0.9F, .doublings = 3U}, .inclination = 1.1F, .azimuth = 1.9F}, .second = {.absorption = {26.0F, 130.0F, 420.0F}, .scattering = {60.0F, 75.0F, 95.0F}, .ior = 1.54F, .dispersion = 0.018F}, .share = 0.67F, .clouding = 1.8F, .cloud = 0.01F, .stretch = 1.0F, .hurst = 0.7F},
    .inclusions = {{.content = 0.0036F, .diameter = 8.0e-4F, .spread = 1.5F, .depth = {0.05F, 0.9F}, .elongation = 0.3F, .disorder = 3.1416F, .clustering = 1.8F, .cluster = 0.015F}, {.color = {0.045F, 0.018F, 0.006F, 1.0F}, .content = 0.0024F, .diameter = 8.0e-4F, .spread = 1.6F, .elongation = 1.4F, .disorder = 3.1416F, .depth = {0.1F, 0.8F}, .clustering = 2.0F, .cluster = 0.02F, .raggedness = 0.4F, .seed = 1U}},
    .clefts = {{.cracks = {.walls = {.amplitude = 0.0015F, .reach = 0.02F, .hurst = 0.9F, .ductility = 1.0F}, .across = 0.012F, .along = 0.02F, .down = 0.012F, .attitude = {.strike = 0.9F, .lean = 0.95F}, .turn = 0.7F, .spread = 1.0F, .bend = 0.6F, .share = 0.16F, .aperture = 1.0e-5F, .aperture_spread = 0.4F, .scaling = 0.5F, .sheets = 1U, .ratio = 0.5F, .taper = 0.5F, .segment = 1.0F}, .depth = 0.009F, .air = 0.22F, .hackle = 8.0e-4F, .contrast = 1.0F}},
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
