#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/lights.h"
#include "graphics/shading/surface_layers.h"
#include "texel.h"

namespace shading {

// --- [TYPES] ---------------------------------------------------------------------------

struct Tangent_plane {
    float3 across;
    float3 down;
    float3 outward;

    auto geometric_normal() const -> float3 {
        const float3 normal = safe_normalize(metal::cross(down, across));
        return metal::select(outward, metal::copysign(1.0F, metal::dot(normal, outward)) * normal, bool3(metal::any(normal != 0.0F)));
    }

    auto dual_basis(const float3 normal) const -> metal::float2x3 {
        const float3 x = metal::cross(down, normal);
        return metal::float2x3(x, metal::cross(normal, across)) * safe_div(1.0F, metal::dot(x, across));
    }

    auto tilted(const float2 slope) const -> float3 {
        const float3 normal = geometric_normal();
        return safe_normalize(normal - dual_basis(normal) * slope);
    }
};

template <uint Most = metal_most_lamps>
struct Surroundings {
    Environment environment;
    Lamps<Most> lamps;
    float3 point;

    template <typename Sparkle>
    auto reflected(const Mirror_lobe lobe, const Sparkle sparkle) const -> float3 {
        const float3 room = environment.reflected(lobe);
        const float weight = sparkle(lobe.axis, lobe.slope());
        const auto flashed = [&] { return room + (weight - 1.0F) * metal::fdim(room, M_1_PI_F * environment.irradiance(lobe.axis)); };
        return (weight == 1.0F ? room : flashed()) + lamps.reflected(point, lobe, sparkle);
    }

    auto irradiance(const float3 normal) const -> float3 { return environment.irradiance(normal) + lamps.irradiance(point, normal); }
};

template <typename Around>
struct Sheltered_surroundings {
    Around around;
    float3 outward;
    float3 open;
    float seen;
    float3 returned;
    float3 softened;
    float3 spreading;

    auto is_sheltered(const float3 direction) const -> bool { return seen < 1.0F && metal::dot(direction, outward) > 0.0F; }

    template <typename Sparkle>
    auto reflected(const Mirror_lobe lobe, const Sparkle sparkle) const -> float3 {
        const auto shared = [&] {
            const float rim = metal::acos(metal::sqrt(1.0F - seen));
            const float away = metal::acos(metal::clamp(metal::dot(lobe.axis, open), -1.0F, 1.0F));
            const float spread = metal::atan(metal::max(lobe.slope(), Mirror_lobe::narrowest));
            return metal::smoothstep(-spread, spread, rim - away);
        };
        const float share = is_sheltered(lobe.axis) ? shared() : 1.0F;
        return mixed(share, [&] { return M_1_PI_F * returned * irradiance(outward); }, [&] { return around.reflected(lobe, sparkle); });
    }

    auto arriving(const float3 normal) const -> float3 {
        return is_sheltered(normal) ? safe_div(float3(seen), 1.0F - returned * (1.0F - seen)) * around.irradiance(safe_normalize(metal::mix(open, normal, seen))) : around.irradiance(normal);
    }

    auto irradiance(const float3 normal) const -> float3 {
        const bool spreads = metal::any(spreading > 0.0F) && metal::dot(normal, outward) > 0.0F;
        return spreads ? metal::mix(arriving(normal), arriving(softened), spreading) : arriving(normal);
    }
};

struct Lit_texel {
    metal_surface_properties surface;
    metal::float3x3 frame;
    metal::float3x3 coat_frame;
    float3 outward;
    float3 open;
    float3 softened;
    Glints glints;
    float seen;
    float3 base_slope_covariance;
    float3 coat_slope_covariance;
    bool front;

    static constexpr constant float grazing_cosine = 0x1p-7F;
    static constexpr constant float clearest_variance = 0x1p-13F;

    [[gnu::always_inline]] static auto facing(const material_texel texel, const Tangent_plane plane, const float3 toward, const float2 place = float2(0.0F), const float2 footprint = float2(0.0F)) -> Lit_texel {
        const float side = 1.0F - 2.0F * float(metal::dot(plane.outward, toward) < 0.0F);
        const float3 outward = side * plane.outward;
        const float3 geometric_normal = plane.geometric_normal();
        const auto axes = plane.dual_basis(geometric_normal);
        const float handedness = metal::copysign(1.0F, metal::dot(metal::cross(plane.across, plane.down), geometric_normal));
        const float lowest = metal::min(metal::dot(outward, toward), grazing_cosine);
        const auto tilted_by = [&](const float2 slope) { return side * plane.tilted(slope); };
        const auto framed = [&](const float2 slope) {
            const float3 tilted = tilted_by(slope);
            const float3 normal = safe_normalize(tilted + metal::fdim(grazing_cosine, metal::dot(tilted, toward)) * toward);
            const float3 mirrored = metal::reflect(-toward, normal);
            const float rise = metal::dot(mirrored, outward);
            const float3 raised = metal::sqrt(1.0F - lowest * lowest) * safe_normalize(mirrored - rise * outward) + lowest * outward;
            return basis(rise < lowest ? safe_normalize(toward + raised) : normal, plane.across);
        };
        const auto detail = [&](const metal::float3x3 at, const float trace, const float2 directional) {
            const metal::float2x2 slopes(float2(trace + directional.x, directional.y), float2(directional.y, trace - directional.x));
            const auto chart = metal::float2x2(at[0] * axes, at[1] * axes) * metal::dot(geometric_normal, at[2]);
            const auto local = metal::transpose(chart) * slopes * chart;
            return float3(local[0].x, local[1].y, local[0].y);
        };
        const auto base = framed(float2(texel.slope));
        const auto coat = framed(float2(texel.coat_slope));
        return {
            .surface = resolve_surface(texel, float2(1.0F, side * handedness)),
            .frame = base,
            .coat_frame = coat,
            .outward = outward,
            .open = safe_normalize(basis(geometric_normal, plane.across) * (float3(1.0F, handedness, 1.0F) * float3(texel.sky))),
            .softened = tilted_by(float2(texel.spread_slope)),
            .glints = {place, footprint, texel.glint_density, texel.glint_roughness},
            .seen = side > 0.0F && metal::any(float3(texel.sky) != 0.0F) ? metal::saturate(texel.visibility) : 1.0F,
            .base_slope_covariance = detail(base, texel.slope_variance, float2(texel.slope_covariance)),
            .coat_slope_covariance = detail(coat, texel.coat_slope_variance, float2(texel.coat_slope_covariance)),
            .front = side > 0.0F,
        };
    }

    // --- [OPTICS]

    [[gnu::always_inline]] static auto resolve_surface(const thread material_texel& texel, const float2 upward) -> metal_surface_properties {
        const auto& held = texel.surface;
        const float depth = metal::fdim(texel.coat_height, texel.height);
        const float pooled = held.coat_thickness > 0.0F && depth > 0.0F ? depth / held.coat_thickness : 1.0F;
        return with<&metal_surface_properties::coat, &metal_surface_properties::anisotropy, &metal_surface_properties::coat_anisotropy>(held,
            float4(metal::powr(held.coat.rgb, float3(pooled)), held.coat.a),
            held.anisotropy * upward,
            held.coat_anisotropy * upward);
    }

    // --- [LIGHT]

    auto agrees(const float3 direction) const -> bool { return metal::dot(direction, frame[2]) * metal::dot(direction, outward) > 0.0F; }

    auto passage(const float3 toward, const float exterior_ior) const -> Passage {
        return {.view = toward, .ior = exterior_ior, .within = !front && surface.thin_wall < 0.5F, .walked = front, .glints = glints};
    }

    auto variance() const -> float {
        const float alpha = surface.roughness * surface.roughness;
        return metal::saturate(metal::fma(alpha, alpha, 0.5F * (base_slope_covariance.x + base_slope_covariance.y)));
    }

    auto is_clear_pane() const -> bool {
        const float covered = metal::max3(surface.coat.a, surface.fuzz.a, surface.film_weight) + surface.haze + surface.conductor.a;
        return covered <= 0.0F && metal::min(surface.thin_wall, surface.transmission.a) >= 1.0F && variance() <= clearest_variance;
    }

    auto spreading() const -> float3 {
        const float3 beneath = surface.subsurface.rgb * surface.subsurface.a;
        const float3 opaque = surface.base.rgb * surface.base.a * (1.0F - surface.subsurface.a);
        const float3 radius = surface.subsurface_radius.rgb;
        return (1.0F - surface.thin_wall) * safe_div(beneath, beneath + opaque) * safe_div(radius, float3(metal::max3(radius.x, radius.y, radius.z)));
    }

    template <typename Around>
    auto lit(const Around around, const float3 toward, const float exterior_ior, const float white_luminance) const -> float3 {
        const auto response = viewed(layered(surface, frame, coat_frame, base_slope_covariance, coat_slope_covariance), with<&Passage::walked>(passage(toward, exterior_ior), false));
        const metal::float2x3 colors = reflectances();
        return response.lit(Sheltered_surroundings<Around>{around, outward, open, seen, metal::saturate(colors[0] + colors[1]), softened, spreading()})
               + safe_div(response.emitted(), float3(white_luminance));
    }

    auto reflectances() const -> metal::float2x3 {
        const float3 opaque = metal::mix(surface.base.rgb * surface.base.a, surface.subsurface.rgb, surface.subsurface.a);
        const float3 dielectric = normal_reflectance(surface.ior) * surface.specular.a * surface.specular.rgb;
        return {
            metal::mix(opaque, float3(1.0F), surface.transmission.a) * (1.0F - surface.conductor.a),
            metal::mix(dielectric, surface.conductor_weight * surface.conductor.rgb, surface.conductor.a) + surface.coat.a * normal_reflectance(surface.coat_ior)
        };
    }
};

}

#endif
