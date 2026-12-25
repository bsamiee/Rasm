#pragma once

#include "stage.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_texture {
    simd_float4 color MEANING("Color in linear Rec.709 and coverage, each control taking a value or the picture that varies it");
    simd_float4 emission MEANING("Color of the light it gives off, linear Rec.709, and its luminance in cd/m2");
    packed_float3 normal PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction the face looks, right, down and out, as a normal map between -1 and 1 states it");
    float metalness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the surface that is bare metal");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the face");
    float ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction where it is no metal");
    float film PARAMETER(parameter_unit_micrometer, 0.0F, 3.0F, "Thickness of a clear film over it, 0 for none") USUAL(0.0F, 0.8F);
    float film_ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction of the film");
    STAGE
} material_texture;

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_texture material_texture_photograph = {.color = {1.0F, 1.0F, 1.0F, 1.0F}, .normal = {0.0F, 0.0F, 1.0F}, .roughness = 0.5F, .ior = 1.5F, .film_ior = 1.4F};
PRESET material_texture material_texture_soap_film = {.color = {0.02F, 0.02F, 0.02F, 1.0F}, .normal = {0.0F, 0.0F, 1.0F}, .roughness = 0.02F, .ior = 1.5F, .film = 0.42F, .film_ior = 1.33F};

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_texture::operator()(const Surface_state held) const -> Surface_state {
    auto surface = dielectric_surface(color.rgb, roughness);
    surface.conductor = float4(color.rgb, metalness);
    surface.emission = emission;
    surface.ior = ior;
    surface.film_weight = float(film > 0.0F);
    surface.film_thickness = film;
    surface.film_ior = film_ior;
    const float2 slope = -float2(normal[0], normal[1]) / metal::max(normal[2], FLT_EPSILON);
    return held.replaced(surface, color.a, held.constituent).raised(Dual<2>(0.0F, held.site.differential(float3(slope, 0.0F)) * color.a));
}

#endif
