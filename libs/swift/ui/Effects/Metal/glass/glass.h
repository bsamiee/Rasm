#pragma once

#include "effect.h"
#include "graphics/effects/glass.h"
#include "graphics/effects/material.h"
#include "graphics/shading/optics.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto glass_reflected(const Site at, const float4 through, const float3 normal, const shader_glass_lighting settings, const float reflectance, const float gain = 1.0F) -> float4 {
    const auto lights = at.items<shader_finish_light>();
    const auto resolve = [&] {
        const float3 reflected = fold(0U, settings.count, 1U, float3(0.0F), [&](const uint index, const float3 sum) {
            const shader_finish_light light = lights[index];
            const float3 half_vector = safe_normalize(light.direction.xyz + float3(0.0F, 0.0F, 1.0F));
            const float cosine = metal::saturate(metal::dot(normal, half_vector));
            const float width = settings.roughness * settings.roughness + light.direction.w * light.direction.w;
            return metal::fma(light.color.rgb, float3(metal::fast::powr(cosine, metal::max(1.0F, 2.0F / width))), sum);
        });
        return float4(metal::mix(through.rgb, (through.a * gain) * reflected, metal::saturate(reflectance)), through.a);
    };
    return settings.count != 0U && reflectance > 0.0F ? resolve() : through;
}

static inline auto glass_dome(const float2 local, const float2 half_size, const float height) -> Optical_surface {
    const float2 r = local / metal::max(float2(FLT_MIN), half_size);
    return {safe_normalize(float3(2.0F * height * r / metal::max(float2(FLT_MIN), half_size), 1.0F)), height * metal::saturate(1.0F - metal::length_squared(r))};
}
