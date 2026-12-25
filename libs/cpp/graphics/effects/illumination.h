#pragma once

#include "../shading/lights.h"
#include "../shading/parameter.h"
#include "material.h"

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_most_lamps = 32 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shader_illumination {
    metal_studio studio MEANING("Room a surface mirrors, its sky toward the top of the screen");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of the surface") USUAL(0.05F, 0.5F);
    uint32_t lamps PARAMETER(parameter_unit_one, 0.0F, shader_most_lamps, "Lights read after the record of the effect");
    packed_float2 reflectance MEANING("Share mirrored at every angle, and factor on the Fresnel reflectance");
    packed_float2 bearing MEANING("Unit direction on the screen toward the strongest lamp");
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light an edge facing away from that lamp keeps");
} shader_illumination;

static_assert(sizeof(shader_illumination) == 84U && alignof(shader_illumination) == 4U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__
#include "../shading/fields.h"
#include "../shading/microfacet.h"

struct Illumination {
    shader_illumination held;
    const device shader_finish_light* lamps;

    auto mirrored(const float cosine, const float index) const -> float { return metal::saturate(held.reflectance.x + held.reflectance.y * dielectric_fresnel(cosine, index)); }

    auto edge(const float2 slope) const -> float { return metal::mix(held.shade, 1.0F, metal::saturate(metal::dot(slope, float2(held.bearing)))); }

    auto reflected(const float3 normal, const float index, const float slope_variance) const -> float3 {
        constexpr float3 view(0.0F, 0.0F, 1.0F);
        const metal::float3x3 frame = shading::basis(normal);
        const auto facets = shading::Microfacets::rough(held.roughness, float2(0.0F), slope_variance);
        const float3 mirror = metal::reflect(-view, normal);
        const float3 room = shading::studio_radiance(held.studio, float3(mirror.x, mirror.z, -mirror.y), facets.alpha());
        return fold(Steps<shader_most_lamps>(held.lamps), mirrored(normal.z, index) * room, [&](const uint slot, const float3 light) {
            const shader_finish_light lamp = lamps[slot];
            const float3 half_vector = safe_normalize(lamp.direction.xyz + view);
            const float disc_variance = lamp.direction.w * lamp.direction.w / 8.0F;
            const float seen = facets.widened(disc_variance).reflected(view * frame, lamp.direction.xyz * frame, half_vector * frame).x;
            return light + seen * mirrored(metal::dot(view, half_vector), index) * lamp.color.rgb;
        });
    }
};
#endif
