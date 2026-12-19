#pragma once

#include "effect.h"
#include "graphics/effects/glass.h"
#include "graphics/effects/material.h"
#include "graphics/shading/optics.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto glass_sampler(const Layer_site at) {
    const float2 inset = metal::min(0.5F * at.site.pixel, 0.5F * at.site.bounds.zw);
    const float2 first = at.site.bounds.xy + inset;
    const float2 last = at.site.bounds.xy + at.site.bounds.zw - inset;
    return [at, first, last](const float2 point) { return at.site.linear(at.clamped(metal::clamp(point, first, last))); };
}

static inline auto glass_reflected(const Site at, const float4 through, const float3 normal, const shader_glass_lighting settings, const float reflectance, const float gain = 1.0F) -> float4 {
    const auto lights = at.items<shader_finish_light>();
    const auto reflected = [&](const auto& self, const uint index, const float3 sum) __attribute__((always_inline)) -> float3 {
        const shader_finish_light light = lights[index];
        const float3 half_vector = safe_normalize(light.direction.xyz + float3(0.0F, 0.0F, 1.0F));
        const float cosine = metal::saturate(metal::dot(normal, half_vector));
        const float width = settings.roughness * settings.roughness + light.direction.w * light.direction.w;
        const float3 next = metal::fma(light.color.rgb, float3(metal::fast::powr(cosine, metal::max(1.0F, 2.0F / width))), sum);
        return index + 1U < settings.count ? self(self, index + 1U, next) : next;
    };
    const auto resolve = [&] {
        const float3 environment = metal::saturate(reflected(reflected, 0U, float3(0.0F)) * gain);
        return float4(metal::mix(through.rgb, through.a * environment, metal::saturate(reflectance)), through.a);
    };
    return settings.count != 0U && reflectance > 0.0F ? resolve() : through;
}

static inline auto glass_dome(const float2 local, const float2 half_size, const float height) -> Optical_surface {
    const float2 r = local / metal::max(float2(FLT_MIN), half_size);
    return {safe_normalize(float3(2.0F * height * r / metal::max(float2(FLT_MIN), half_size), 1.0F)), height * metal::saturate(1.0F - metal::length_squared(r))};
}
