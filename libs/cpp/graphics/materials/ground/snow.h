#pragma once

#include "granular.h"
#include "graphics/materials/composition.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) material_snow {
    material_bed bed MEANING("Drifts, ripples the wind cut and feet that sank in. Its body describes the crystals exposed at the surface");
    material_layer cover MEANING("Snow over the ground it fell on, matter that piled up adding to its thickness");
    material_medium ice MEANING("Ice inside the grains, including light scattered by inclusions within the ice. The grain boundaries scatter separately");
    float density PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the volume that is ice as the snow lies") USUAL(0.05F, 0.5F);
    float compaction PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the volume that is ice under a foot") USUAL(0.3F, 0.65F);
    float radius PARAMETER(parameter_unit_meter, 0.00001F, 0.01F, "Radius of the spheres of ice with as much surface as its grains") USUAL(0.00005F, 0.001F);
    float sparkle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of surface grains with exposed, clear facets");
    packed_float3 dirt PARAMETER(parameter_unit_per_meter, 0.0F, 10000.0F, "Light that soot, dust and soil in it absorb per channel") USUAL(0.0F, 30.0F);
    STAGE
} material_snow;

#ifdef __METAL_VERSION__

#include "graphics/materials/aggregates/packing.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_snow::operator()(const Surface_state substrate) const -> Surface_state {
    constexpr float asymmetry = 0.89F;
    constexpr float shadow = 1.5F;
    const Particle_bed drift = bed.formed(substrate.with<&Surface_state::height, &Surface_state::coat, &Surface_state::wear>(Dual<2>(), Dual<2>(), 0.0F));
    const Surface_state deposition = drift.surface();
    const float ice_fraction = metal::mix(density, metal::max(density, compaction), deposition.wear);
    const float dirt_concentration = uneven(substrate.stock.point, bed.patch, brownian, bed.mottle, substrate.stock.footprint(), branch(bed.seed, 4U));
    const float3 absorption = float3(ice.absorption) * ice_fraction + float3(dirt) * dirt_concentration;
    const float boundaries = shadow * safe_div(ice_fraction, radius) * (1.0F - bed.moisture * bed.porosity);
    const float3 inclusions = float3(ice.scattering) * ice_fraction;
    const float inside = metal::dot(inclusions, float3(1.0F / 3.0F));
    const float forward = metal::mix(asymmetry, ice.asymmetry, safe_div(inside, inside + boundaries));
    const float depth = metal::max(cover.thickness + deposition.coat.value - substrate.coat.value * cover.leveling, 0.0F);
    const auto body = material_medium{absorption, inclusions + boundaries, forward, ice.ior, ice.dispersion}.filling(deposition.surface, depth);
    const auto snow = with<&metal_surface_properties::transmission>(recolored(body, body.subsurface.rgb * drift.grain_tone), float4(body.transmission.rgb, 0.0F));
    const auto beneath = with<&metal_surface_properties::roughness, &metal_surface_properties::ior, &metal_surface_properties::haze>(substrate.surface, snow.roughness, snow.ior, snow.haze);
    const float buried = 1.0F - metal::exp(-safe_div(depth, radius));
    const float facets = sparkle * ice_fraction * (1.0F - bed.moisture) * (1.0F - deposition.wear) * buried;
    const float facet_density = safe_div(facets, M_PI_F * radius * radius);
    const auto exposed = phase_mixed(snow, deposition.surface, facets);
    const auto skin = deposition.with<&Surface_state::surface, &Surface_state::glint_density, &Surface_state::glint_roughness>(
        phase_mixed(exposed, beneath, body.transmission.a), facet_density, metal::mix(0.05F, 0.4F, bed.moisture));
    return cover.share > 0.0F && ice_fraction > 0.0F ? cover(substrate, skin, cover.share) : substrate;
}

#endif
