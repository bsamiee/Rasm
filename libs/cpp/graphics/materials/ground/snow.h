#pragma once

#include "../composition.h"
#include "granular.h"
#include "../../shading/primitives.h"
#include "../stage.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) material_snow {
    material_bed bed MEANING("Drifts, ripples the wind cut, crystals of the face and feet that sank in. Its body gives the gloss, while ice, air and dirt give the color");
    material_layer cover MEANING("Snow over the ground it fell on, matter that piled up adding to its thickness");
    material_medium ice MEANING("Ice its grains are made of. Air between them scatters, so its own scattering stays out");
    float density PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the volume that is ice as the snow lies") USUAL(0.05F, 0.5F);
    float compaction PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the volume that is ice under a foot") USUAL(0.3F, 0.65F);
    float radius PARAMETER(parameter_unit_meter, 0.00001F, 0.01F, "Radius of the spheres of ice with as much surface as its grains") USUAL(0.00005F, 0.001F);
    packed_float3 dirt PARAMETER(parameter_unit_per_meter, 0.0F, 10000.0F, "Light that soot, dust and soil in it absorb per channel") USUAL(0.0F, 30.0F);
    STAGE
} material_snow;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_snow::operator()(const Surface_state held) const -> Surface_state {
    constexpr float asymmetry = 0.89F;
    constexpr float shadow = 1.5F;
    const Surface_state fallen = held.with<&Surface_state::height, &Surface_state::coat, &Surface_state::wear>(Dual<2>(), Dual<2>(), 0.0F) >> bed;
    const float solid = metal::mix(density, compaction, fallen.wear);
    const float gathered = uneven(held.stock.point, bed.patch, brownian, bed.mottle, held.stock.footprint(), branch(bed.seed, 4U));
    const float3 absorption = float3(ice.absorption) * solid + float3(dirt) * gathered;
    const float scattering = shadow * solid / radius * (1.0F - bed.moisture * bed.porosity);
    const float depth = metal::max(cover.thickness + fallen.height.value, 0.0F);
    const auto body = filled(fallen.surface, material_medium{absorption, float3(scattering), asymmetry, ice.ior, ice.dispersion}, depth);
    const auto packed = with<&metal_surface_properties::base, &metal_surface_properties::transmission>(body, float4(body.subsurface.rgb, 1.0F), float4(body.transmission.rgb, 0.0F));
    return cover(held, fallen.with<&Surface_state::surface>(phase_mixed(packed, held.surface, body.transmission.a)), cover.share);
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_snow material_snow_fresh = {
    .bed = {.body = {.color = {1.0F, 1.0F, 1.0F}, .roughness = 0.5F, .ior = 1.31F}, .swell = {.amplitude = 0.014F, .reach = 0.9F, .hurst = 0.85F, .ductility = 1.0F}, .grain = 0.004F, .relief = 0.0004F, .persistence = 0.62F, .porosity = 0.9F, .seed = 1U},
    .ice = material_medium_ice,
    .cover = {.share = 1.0F, .thickness = 0.12F, .leveling = 0.85F, .blend = 0.002F}, .density = 0.1F, .compaction = 0.3F, .radius = 0.0001F
};
PRESET material_snow material_snow_drifted = {
    .bed = {.body = {.color = {1.0F, 1.0F, 1.0F}, .roughness = 0.42F, .ior = 1.31F}, .swell = {.amplitude = 0.03F, .reach = 1.2F, .hurst = 0.85F, .ductility = 1.0F}, .ripples = {.wavelength = 0.16F, .index = 14.0F, .repose = 0.8F, .wind = 0.6F, .run = 3.0F, .spread = 0.35F, .seed = 2U}, .grain = 0.003F, .relief = 0.00025F, .persistence = 0.6F, .mottle = 0.3F, .patch = 0.5F, .porosity = 0.8F, .seed = 3U},
    .ice = material_medium_ice,
    .cover = {.share = 1.0F, .thickness = 0.15F, .leveling = 0.85F, .blend = 0.002F}, .density = 0.35F, .compaction = 0.45F, .radius = 0.00015F, .dirt = {0.05F, 0.055F, 0.07F}
};
PRESET material_snow material_snow_trodden = {
    .bed = {.body = {.color = {1.0F, 1.0F, 1.0F}, .roughness = 0.4F, .ior = 1.31F}, .swell = {.amplitude = 0.012F, .reach = 0.45F, .hurst = 0.85F, .ductility = 1.0F}, .treads = {.width = 0.11F, .size = 0.3F, .pitch = 0.015F, .tread = 0.005F, .spacing = 0.42F, .share = 0.9F, .depth = 0.05F, .steepness = 4.5F, .crumbling = 0.006F, .disorder = 3.1416F, .seed = 4U}, .grain = 0.012F, .relief = 0.0014F, .persistence = 0.6F, .mottle = 0.5F, .patch = 0.3F, .porosity = 0.8F, .seed = 5U},
    .ice = material_medium_ice,
    .cover = {.share = 1.0F, .thickness = 0.1F, .leveling = 0.85F, .blend = 0.002F}, .density = 0.2F, .compaction = 0.5F, .radius = 0.00025F, .dirt = {0.12F, 0.14F, 0.19F}
};
PRESET material_snow material_snow_melting = {
    .bed = {.body = {.color = {1.0F, 1.0F, 1.0F}, .roughness = 0.3F, .ior = 1.31F}, .swell = {.amplitude = 0.012F, .reach = 0.4F, .hurst = 0.85F, .ductility = 1.0F}, .treads = {.width = 0.11F, .size = 0.3F, .pitch = 0.015F, .tread = 0.003F, .spacing = 0.8F, .share = 0.5F, .depth = 0.02F, .steepness = 2.0F, .crumbling = 0.004F, .disorder = 3.1416F, .seed = 6U}, .grain = 0.008F, .relief = 0.0008F, .persistence = 0.6F, .mottle = 1.4F, .patch = 0.35F, .moisture = 0.35F, .porosity = 0.5F, .seed = 7U},
    .ice = material_medium_ice,
    .cover = {.share = 1.0F, .thickness = 0.018F, .leveling = 0.85F, .blend = 0.002F}, .density = 0.5F, .compaction = 0.65F, .radius = 0.0007F, .dirt = {7.0F, 9.5F, 15.0F}
};

