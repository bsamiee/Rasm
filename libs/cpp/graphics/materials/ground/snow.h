#pragma once

#include "../structure/solids.h"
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
    const auto beneath = with<&metal_surface_properties::roughness, &metal_surface_properties::ior, &metal_surface_properties::haze>(held.surface, packed.roughness, packed.ior, packed.haze);
    return cover(held, fallen.with<&Surface_state::surface>(phase_mixed(packed, beneath, body.transmission.a)), cover.share);
}

#endif
