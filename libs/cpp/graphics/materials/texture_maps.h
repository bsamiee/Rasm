#pragma once

#include "stage.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) SUBJECT(light) material_texture {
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
    float transmission PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light entering the body that passes through it");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Way through the body on which light takes the color of its clear part, 0 for a thin sheet with the color of its face") USUAL(0.0F, 0.1F);
    float coat PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face under a clear varnish");
    simd_float4 specular PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Tint of the highlight where it is no metal, linear Rec.709, and its strength");
    simd_float4 fuzz PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color of the fibers standing on it, linear Rec.709, and their share");
    packed_float3 clear COLOR("Color light has after that way through the clear part, linear Rec.709");
    float fuzz_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the fibers");
    float coat_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the varnish");
    float occlusion PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sky a picture of shade leaves, before the relief takes its own");
    STAGE
#ifdef __METAL_VERSION__
    auto leans() const -> bool { return metal::any(float3(normal) != 0.0F); }
#endif
} material_texture;

typedef struct ROLE(finish, 0.1F) SUBJECT(relief) material_displacement {
    float height PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Height added to the surface, which a field may vary by a picture, a noise or the distance to an edge") USUAL(-0.05F, 0.05F);
    STAGE
} material_displacement;

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float stored_rounding = 0x1p-7F;

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_texture::operator()(const Surface_state held) const -> Surface_state {
    auto surface = dielectric_surface(color.rgb, roughness);
    surface.conductor = float4(color.rgb, metalness);
    surface.emission = emission;
    surface.ior = ior;
    surface.film_weight = float(film > 0.0F);
    surface.film_thickness = film;
    surface.film_ior = film_ior;
    surface.specular = specular;
    surface.transmission = float4(depth > 0.0F ? float3(clear) : color.rgb, transmission);
    surface.transmission_depth = depth;
    surface.thin_wall = float(transmission > 0.0F && depth <= 0.0F);
    surface.coat.a = coat;
    surface.coat_roughness = coat_roughness;
    surface.fuzz = fuzz;
    surface.fuzz_roughness = fuzz_roughness;
    const float3 facing(normal);
    const auto leaning = [&]() -> Dual<2> {
        const float outward = metal::max(facing.z, FLT_EPSILON);
        const float scattered = metal::max(1.0F - metal::length_squared(facing) - stored_rounding, 0.0F) / (outward * outward);
        const float step = 0.5F * (metal::length_squared(held.site.dx) + metal::length_squared(held.site.dy));
        return {height, held.site.differential(float3(-facing.xy / outward, 0.0F)), metal::float2x2(0.0F), 0.0F, scattered * step};
    };
    return held.with<&Surface_state::local_visibility>(held.local_visibility * metal::mix(1.0F, occlusion, color.a))
        .replaced(surface, color.a, held.constituent, held.pores)
        .raised((leans() ? leaning() : Dual<2>(height)) * color.a);
}

inline auto material_displacement::operator()(const Surface_state held) const -> Surface_state { return held.raised(height); }

#endif
