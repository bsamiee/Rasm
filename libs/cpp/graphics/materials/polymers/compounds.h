#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_flake {
    packed_float3 color REFLECTANCE("Reflectance of a flake at normal incidence, linear Rec.709");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face flakes cover where they lie flat, 0 for none") USUAL(0.0F, 0.4F);
    float size PARAMETER(parameter_unit_meter, 0.000001F, 0.005F, "Breadth of a flake") USUAL(0.00001F, 0.0003F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a flake's face and of their lie") USUAL(0.15F, 0.5F);
} material_flake;

typedef struct ROLE(substance, 0.1F) material_compound {
    packed_float3 color COLOR("Color of the filled body, linear Rec.709");
    float scattered PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light that scatters inside that body");
    packed_float3 radius PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean free path of that light per channel") USUAL(0.0003F, 0.005F);
    packed_float3 tint COLOR("Color light reaches after the depth, linear Rec.709");
    float clearness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light that crosses the body");
    packed_float3 cloudiness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Scattering of that light per channel over the depth");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance inside the body after which light has the tint, 0 for a body too clear to measure");
    float dispersion PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Reciprocal of the Abbe number") USUAL(0.0F, 0.04F);
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.5F, "Index of refraction") USUAL(1.4F, 1.6F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness a polished mold leaves");
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the reflection a wider lobe takes, as fillers and crystallites below the face scatter it");
    float haze_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of that lobe between the roughness and 1");
    float diffuse_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Flattening of the body's falloff, as fillers at a matte face turn light back");
    float hardness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mohs over 10") USUAL(0.05F, 0.35F);
    material_flake flake MEANING("Metal or pearl flakes stirred into the resin");
    STAGE
} material_compound;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OPTICS]

[[gnu::always_inline]] static inline auto turbid(const metal_surface_properties surface, const float3 absorption, const float scattering) -> metal_surface_properties {
    const auto clouded = [&] {
        const float whole = 1.0F + scattering;
        const Pigment added{Band_spectrum::reflecting(absorption), scattering};
        const auto returned = [&](const float4 clean) { return float4((Pigment::from(clean.rgb) + added).opaque().color(), clean.a); };
        return with<&metal_surface_properties::base, &metal_surface_properties::subsurface, &metal_surface_properties::subsurface_radius, &metal_surface_properties::transmission>(surface,
            returned(surface.base),
            returned(surface.subsurface),
            float4(surface.subsurface_radius.xyz / whole, surface.subsurface_radius.w),
            float4(surface.transmission.rgb * metal::exp(-absorption), surface.transmission.a * metal::exp(-scattering)));
    };
    return scattering > 0.0F || metal::any(absorption > 0.0F) ? clouded() : surface;
}

[[gnu::always_inline]] static inline auto refaced(const metal_surface_properties surface, const float roughness, const float share) -> metal_surface_properties {
    const float bare = share * (1.0F - surface.coat.a);
    return with<&metal_surface_properties::roughness, &metal_surface_properties::haze_roughness, &metal_surface_properties::coat_roughness>(surface,
        mixed_roughness(surface.roughness, roughness, bare),
        mixed_roughness(surface.haze_roughness, metal::max(surface.haze_roughness, roughness), bare),
        mixed_roughness(surface.coat_roughness, roughness, share * surface.coat.a));
}

[[gnu::always_inline]] static inline auto dulled(const metal_surface_properties surface, const float added, const float share) -> metal_surface_properties {
    const float bare = share * (1.0F - surface.coat.a);
    const auto rougher = [&](const float own, const float part) { return mixed_roughness(own, metal::min(own + added, 1.0F), part); };
    return with<&metal_surface_properties::roughness, &metal_surface_properties::haze_roughness, &metal_surface_properties::coat_roughness>(
        surface, rougher(surface.roughness, bare), rougher(surface.haze_roughness, bare), rougher(surface.coat_roughness, share * surface.coat.a));
}

// --- [UNEVENNESS]

static inline auto uneven(const Surface_location at, const float patch, const float deviation, const uint seed) -> Dual<2> {
    return deviation * patch > 0.0F ? uneven(ruggedness(at, float3(patch), metal::exp2(-brownian), seed), deviation) : Dual<2>(1.0F);
}

// --- [COMPOUND]

[[gnu::always_inline]] inline auto material_compound::operator()(const Surface_state held) const -> Surface_state {
    const metal_surface_properties host = held.surface;
    const auto filled = with<&metal_surface_properties::base, &metal_surface_properties::conductor, &metal_surface_properties::subsurface, &metal_surface_properties::subsurface_radius>(
        host, float4(float3(color), 1.0F), float4(host.conductor.rgb, 0.0F), float4(float3(color), scattered), float4(float3(radius), 0.0F));
    const auto cleared = with<&metal_surface_properties::transmission, &metal_surface_properties::transmission_depth, &metal_surface_properties::scattering, &metal_surface_properties::dispersion>(
        filled, float4(float3(tint), clearness), depth, float4(float3(cloudiness), 0.0F), dispersion);
    const auto face =
        hazed(with<&metal_surface_properties::ior, &metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(cleared, ior, roughness, diffuse_roughness), haze, haze_spread);
    const auto flaked = [&] {
        const auto bed = with<&metal_surface_properties::conductor,
            &metal_surface_properties::edge,
            &metal_surface_properties::conductor_weight,
            &metal_surface_properties::roughness,
            &metal_surface_properties::haze>(face, float4(float3(flake.color), flake.share), float3(1.0F), 1.0F, flake.roughness, metal_surface_properties_dielectric.haze);
        const auto sealed = with<&metal_surface_properties::coat,
            &metal_surface_properties::coat_ior,
            &metal_surface_properties::coat_roughness,
            &metal_surface_properties::coat_anisotropy,
            &metal_surface_properties::coat_darkening>(bed, float4(1.0F), ior, roughness, float2(0.0F), 1.0F);
        return held.with<&Surface_state::surface, &Surface_state::glint_density, &Surface_state::glint_roughness>(sealed, flake.share / (flake.size * flake.size), flake.roughness);
    };
    return (flake.share > 0.0F ? flaked() : held.with<&Surface_state::surface>(face)).with<&Surface_state::conductor, &Surface_state::hardness>(Band_spectrum(), hardness);
}

#endif
