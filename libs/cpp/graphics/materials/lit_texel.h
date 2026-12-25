#pragma once

#ifdef __METAL_VERSION__
#include "../shading/surface_layers.h"
#include "texel.h"

namespace shading {

// --- [TYPES] ---------------------------------------------------------------------------

struct Tangent_plane {
    float3 across;
    float3 down;
    float3 outward;

    auto tilted(const float2 slope) const -> float3 {
        const float3 upright = safe_normalize(metal::cross(down, across));
        const float3 normal = safe_normalize(metal::cross(down + slope.y * upright, across + slope.x * upright));
        return metal::any(normal != 0.0F) ? normal : outward;
    }
};

struct Lit_texel {
    metal_surface_properties surface;
    metal::float3x3 frame;
    metal::float3x3 coat_frame;
    float3 outward;
    float variance;
    bool front;

    static constexpr constant float grazing_cosine = 0x1p-7F;
    static constexpr constant float clearest_variance = 0x1p-13F;

    static auto facing(const material_texel texel, const Tangent_plane plane, const float3 toward) -> Lit_texel {
        const float side = 1.0F - 2.0F * float(metal::dot(plane.outward, toward) < 0.0F);
        const float2 upward(1.0F, -side);
        const float3 outward = side * plane.outward;
        const float lowest = metal::min(metal::dot(outward, toward), grazing_cosine);
        const auto framed = [&](const float2 slope) {
            const float3 tilted = side * plane.tilted(slope);
            const float3 normal = safe_normalize(tilted + metal::fdim(grazing_cosine, metal::dot(tilted, toward)) * toward);
            const float3 mirrored = metal::reflect(-toward, normal);
            const float rise = metal::dot(mirrored, outward);
            const float3 raised = metal::sqrt(1.0F - lowest * lowest) * safe_normalize(mirrored - rise * outward) + lowest * outward;
            return basis(rise < lowest ? safe_normalize(toward + raised) : normal, plane.across);
        };
        return {
            .surface = meant(texel, upward),
            .frame = framed(float2(texel.slope)),
            .coat_frame = framed(float2(texel.coat_slope)),
            .outward = outward,
            .variance = texel.coat_slope_variance,
            .front = side > 0.0F,
        };
    }

    // --- [MEANING]

    static auto meant(const material_texel texel, const float2 upward) -> metal_surface_properties {
        const metal_surface_properties held = texel.surface;
        const float smooth = metal::powr(held.roughness, 4.0F);
        const float widened = smooth + metal::fdim(texel.slope_variance, texel.coat_slope_variance);
        const float depth = metal::fdim(texel.coat_height, texel.height);
        const float pooled = held.coat_thickness > 0.0F && depth > 0.0F ? depth / held.coat_thickness : 1.0F;
        return with<&metal_surface_properties::coat, &metal_surface_properties::roughness, &metal_surface_properties::anisotropy, &metal_surface_properties::coat_anisotropy>(held,
            float4(metal::powr(held.coat.rgb, float3(pooled)), held.coat.a),
            metal::sqrt(metal::sqrt(widened)),
            safe_div(smooth, widened) * held.anisotropy * upward,
            held.coat_anisotropy * upward);
    }

    // --- [LIGHT]

    auto agrees(const float3 direction) const -> bool { return metal::dot(direction, frame[2]) * metal::dot(direction, outward) > 0.0F; }

    auto passage(const float3 toward, const float exterior_ior) const -> Passage {
        return {.view = toward, .ior = exterior_ior, .variance = variance, .within = !front && surface.thin_wall < 0.5F, .walked = front};
    }

    auto pane() const -> bool {
        const float covered = metal::max3(surface.coat.a, surface.fuzz.a, surface.film_weight) + surface.haze + surface.conductor.a;
        return covered <= 0.0F && metal::min(surface.thin_wall, surface.transmission.a) >= 1.0F && metal::powr(surface.roughness, 4.0F) + variance <= clearest_variance;
    }

    auto reflectances() const -> metal::float2x3 {
        const float3 opaque = metal::mix(surface.base.rgb * surface.base.a, surface.subsurface.rgb, surface.subsurface.a);
        const float3 dielectric = normal_reflectance(surface.ior) * surface.specular.a * surface.specular.rgb;
        return {metal::mix(opaque, float3(1.0F), surface.transmission.a) * (1.0F - surface.conductor.a),
            metal::mix(dielectric, surface.conductor_weight * surface.conductor.rgb, surface.conductor.a) + surface.coat.a * normal_reflectance(surface.coat_ior)};
    }
};

}

#endif
