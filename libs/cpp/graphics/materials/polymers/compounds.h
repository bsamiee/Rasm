#pragma once

#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/coatings/flake_pigments.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.1F) SUBJECT(color) material_compound {
    material_constituent body MEANING("Resin or rubber with its fillers and pigment, its roughness what a polished mold leaves");
    metal_colorant_rows pigments MEANING("Pigments stirred into it, each by its share of the volume");
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the reflection a wider lobe takes, as fillers and crystallites below the face scatter it");
    float haze_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of that lobe between the roughness and 1");
    float diffuse_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Flattening of the body's falloff, as fillers at a matte face turn light back");
    material_flakes flakes MEANING("Metal or pearl flakes stirred into the resin, seen through its face");
    STAGE
} material_compound;

typedef struct ROLE(wear, 0.5F) SUBJECT(age) material_stress_whitening {
    material_marks marks MEANING("Places something pressed in, none at a share of 0");
    float wall PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Thickness of the wall that bends") USUAL(0.001F, 0.004F);
    float yield_strain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Bending strain at which voids open in the plastic") USUAL(0.01F, 0.05F);
    float scattering PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Light those voids scatter at twice that strain over what the sound body does, 0 for none") USUAL(0.0F, 8.0F);
    STAGE
} material_stress_whitening;

typedef struct ROLE(wear, 0.2F) SUBJECT(age) material_bloom {
    packed_float3 color COLOR("Color of the wax, sulfur or plasticizer that rose to the face, linear Rec.709");
    float hiding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the body it hides, 0 changing the shine alone");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the bloomed face");
    float cover PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean share of the face it takes, 0 for none, worn places keeping none");
    float patch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between thick places, 0 for an even film") USUAL(0.01F, 0.2F);
    float contrast PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of that share between places");
    uint32_t seed SEED("Draw of the bloom");
    STAGE
} material_bloom;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COMPOUND]

[[gnu::always_inline]] inline auto material_compound::operator()(const Surface_state held) const -> Surface_state {
    const auto face = hazed(with<&metal_surface_properties::diffuse_roughness>(body.pigmented(pigments).surface(held.surface), diffuse_roughness), haze, haze_spread);
    const Surface_state plain = held.with<&Surface_state::surface, &Surface_state::conductor, &Surface_state::hardness>(face, Band_spectrum(), body.resistance(held.hardness));
    const auto flaked = [&] {
        const Surface_state laden = flakes.over(plain, held.stock, 1.0F);
        return laden.with<&Surface_state::surface>(with<&metal_surface_properties::haze,
            &metal_surface_properties::coat,
            &metal_surface_properties::coat_ior,
            &metal_surface_properties::coat_roughness,
            &metal_surface_properties::coat_anisotropy,
            &metal_surface_properties::coat_darkening>(laden.surface, metal_surface_properties_dielectric.haze, float4(1.0F), body.index(), body.roughness, float2(0.0F), 1.0F));
    };
    return flakes.cover > 0.0F ? flaked() : plain;
}

// --- [STRESS]

[[gnu::always_inline]] inline auto material_stress_whitening::operator()(const Surface_state held) const -> Surface_state {
    const auto pressed = [&] {
        const Dual<2> bent = marks.landed(held.site).rise;
        const auto curvature = metric_relief(held.site, bent).curvature;
        const float mean = 0.5F * (curvature[0][0] + curvature[1][1]);
        const float spread = metal::length(float2(0.5F * (curvature[0][0] - curvature[1][1]), 0.5F * (curvature[0][1] + curvature[1][0])));
        const float strain = 0.5F * wall * (metal::abs(mean) + spread);
        const float voided = yield_strain > 0.0F ? smootherstep(yield_strain, 2.0F * yield_strain, strain) : float(strain > 0.0F);
        return held.with<&Surface_state::surface>(turbid(held.surface, float3(0.0F), scattering * voided)).raised(bent);
    };
    return marks.active() ? pressed() : held;
}

// --- [BLOOM]

[[gnu::always_inline]] inline auto material_bloom::operator()(const Surface_state held) const -> Surface_state {
    const auto risen = [&] {
        const float share = metal::saturate(cover * uneven(held.site, patch, contrast, seed).value) * (1.0F - held.wear);
        const metal_surface_properties host = held.surface;
        const float bare = 1.0F - hiding;
        const auto covered = with<&metal_surface_properties::base,
            &metal_surface_properties::subsurface,
            &metal_surface_properties::transmission,
            &metal_surface_properties::roughness,
            &metal_surface_properties::haze_roughness,
            &metal_surface_properties::coat_roughness>(host,
            metal::mix(host.base, float4(float3(color), 1.0F), hiding),
            float4(host.subsurface.rgb, host.subsurface.a * bare),
            float4(host.transmission.rgb, host.transmission.a * bare),
            mixed_roughness(roughness, host.roughness, host.coat.a),
            metal::max(host.haze_roughness, roughness),
            roughness);
        return held.replaced(covered, share, held.constituent).with<&Surface_state::deposit>(metal::max(held.deposit, share * hiding));
    };
    return cover > 0.0F ? risen() : held;
}

#endif
