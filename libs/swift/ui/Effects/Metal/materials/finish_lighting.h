#pragma once

#include "graphics/effects/lighting.h"
#include "materials/surface_words.h"

#pragma METAL fp math_mode(relaxed)

// --- [MODELS] --------------------------------------------------------------------------

struct Surface_material {
    float4 color;
    float height;
    float2 grain;
    float roughness;
    float metalness;
    float sheen;
    float anisotropy_weight;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto studio_environment(
    const float3 bearing, const float2 roughness_level, const metal::float3x3 colors = metal::float3x3(float3(0.39F, 0.47F, 0.59F), float3(0.56F, 0.42F, 0.30F), float3(0.85F))) -> float3 {
    const float width = roughness_level.x * roughness_level.x;
    const float sky = 0.25F + 0.75F * metal::smoothstep(-0.75F, 0.75F, bearing.y);
    const float edge = metal::fast::exp(-metal::abs(bearing.y + 0.18F) / (0.12F + width));
    const float strip = metal::fast::exp(-metal::abs(bearing.x + 0.37F) / (0.11F + width)) * metal::smoothstep(-0.45F, 0.3F, bearing.y);
    return roughness_level.y * (colors * float3(sky, edge, strip));
}

static inline auto shade_finish(const Surface_lighting surface, const shader_surface_finish finish, const device shader_finish_light* const lights) -> float3 {
    const float3 reflected = metal::reflect(-surface.view, surface.normal);
    const float facing = metal::saturate(metal::dot(surface.view, surface.normal));
    const float fresnel = fresnel_schlick(facing, 0.04F);
    const float3 specular = metal::mix(float3(fresnel), surface.base, surface.metalness);
    const metal::float3x3 colors(finish.sky.rgb * finish.sky.a, finish.horizon.rgb * finish.horizon.a, finish.strip.rgb * finish.strip.a);
    const float3 environment = studio_environment(reflected, float2(surface.roughness, finish.environment), colors);
    const float3 ambient = surface.base * ((1.0F - surface.metalness) * finish.environment) + environment * specular;
    const Surface_lobes lobes = surface_lobes(surface);
    const auto lit = [&](const auto& self, const float3 sum, const uint index) -> float3 {
        return index < finish.lights ? self(self, sum + lit_lobe(lobes, lights[index].direction) * lights[index].color.rgb, index + 1U) : sum;
    };
    return lit(lit, ambient, 0U);
}
