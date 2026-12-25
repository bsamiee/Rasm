#pragma once

#include "stage.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) material_texture {
    float height PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Height over the surface below") USUAL(-0.05F, 0.05F);
    float metalness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the surface that is bare metal");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the face");
    float ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction where it is no metal");
    simd_float4 color COLOR("Color in linear Rec.709 and coverage, each control taking a value or the picture that varies it");
    simd_float4 emission PARAMETER(parameter_unit_one, 0.0F, 10000000.0F, "Color of the light it gives off, linear Rec.709, and its luminance in cd/m2") USUAL(0.0F, 1000.0F);
    packed_float3 normal PARAMETER(
        parameter_unit_one, -1.0F, 1.0F, "Direction the face looks, right, down and out, as a normal map between -1 and 1 states it, 0 in all three taking the slope of the height");
    float film PARAMETER(parameter_unit_micrometer, 0.0F, 3.0F, "Thickness of a clear film over it, 0 for none") USUAL(0.0F, 0.8F);
    float film_ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction of the film");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_state held, const Dual<2> relief) const -> Surface_state;
#endif
} material_texture;

typedef struct ROLE(finish, 0.1F) material_displacement {
    float height PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Height added to the surface, which a field may vary by a picture, a noise or the distance to an edge") USUAL(-0.05F, 0.05F);
#ifdef __METAL_VERSION__
    auto operator()(const Surface_state held, const Dual<2> relief) const -> Surface_state;
#endif
} material_displacement;

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_texture material_texture_photograph = {.color = {1.0F, 1.0F, 1.0F, 1.0F}, .roughness = 0.5F, .ior = 1.5F, .film_ior = 1.4F};
PRESET material_texture material_texture_soap_film = {.color = {0.02F, 0.02F, 0.02F, 1.0F}, .roughness = 0.02F, .ior = 1.0F, .film = 0.42F, .film_ior = 1.33F};

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float stored_rounding = 0x1p-7F;

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_texture::operator()(const Surface_state held, const Dual<2> relief) const -> Surface_state {
    auto surface = dielectric_surface(color.rgb, roughness);
    surface.conductor = float4(color.rgb, metalness);
    surface.emission = emission;
    surface.ior = ior;
    surface.film_weight = float(film > 0.0F);
    surface.film_thickness = film;
    surface.film_ior = film_ior;
    const float3 facing(normal);
    const auto leaning = [&]() -> Dual<2> {
        const float outward = metal::max(facing.z, FLT_EPSILON);
        const float scattered = metal::max(1.0F - metal::length_squared(facing) - stored_rounding, 0.0F) / (outward * outward);
        const float step = 0.5F * (metal::length_squared(held.site.dx) + metal::length_squared(held.site.dy));
        return {relief.value, held.site.differential(float3(-facing.xy / outward, 0.0F)), metal::float2x2(0.0F), relief.variance, scattered * step};
    };
    return held.replaced(surface, color.a, held.constituent).raised((metal::any(facing != 0.0F) ? leaning() : relief) * color.a);
}

inline auto material_displacement::operator()(const Surface_state held, const Dual<2> relief) const -> Surface_state { return held.raised(relief); }

#endif
