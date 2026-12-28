#pragma once

#include "graphics/shading/light/sources.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_most_lamps = 32, shader_shadow_deviations = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(light) shader_illumination {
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
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/surfaces/lobes.h"
#include "material.h"

struct Illumination {
    shader_illumination held;
    const device shader_finish_light* lamps;

    auto mirrored(const float cosine, const float index) const -> float { return metal::saturate(held.reflectance.x + held.reflectance.y * dielectric_fresnel(cosine, index)); }

    auto edge(const float2 slope) const -> float { return metal::mix(held.shade, 1.0F, metal::saturate(metal::dot(slope, float2(held.bearing)))); }

    auto room(const float3 direction, const float spread) const -> float3 { return shading::Studio{held.studio}.radiance(float3(direction.x, direction.z, -direction.y), M_PI_F * spread * spread); }

    auto reflected(const float3 normal, const float index, const float slope_variance, const float3 view = float3(0.0F, 0.0F, 1.0F)) const -> float3 {
        const metal::float3x3 frame = shading::basis(normal);
        const auto facets = shading::Microfacets::rough(held.roughness, float2(0.0F), slope_variance);
        const auto share = [&](const float cosine) { return float3(mirrored(cosine, index)); };
        const float3 surrounded = share(metal::dot(view, normal)) * room(metal::reflect(-view, normal), facets.alpha());
        return fold(Steps<shader_most_lamps>(held.lamps), surrounded, [&](const uint slot, const float3 light) {
            const shader_finish_light lamp = lamps[slot];
            return light + facets.mirrored(view * frame, lamp.direction.xyz * frame, lamp.direction.w, share).value * lamp.color.rgb;
        });
    }
};
#endif
