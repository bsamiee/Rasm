#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/geometry.h"
#include "graphics/shading/light/sources.h"
#include "layers.h"
#include "lobes.h"
#include "properties.h"

namespace shading {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [RELIEF]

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

struct Slope_moments {
    float2 mean = float2(0.0F);
    float variance = 0.0F;
    float2 covariance = float2(0.0F);

    auto squared_widths() const -> metal::float2x2 { return metal::float2x2(float2(variance + covariance.x, covariance.y), float2(covariance.y, variance - covariance.x)); }
};

struct Surface_relief {
    Slope_moments base;
    Slope_moments coat;
    float2 spread_slope = float2(0.0F);
    float3 sky = float3(0.0F, 0.0F, 1.0F);
    float visibility = 1.0F;
};

// --- [SURROUNDINGS]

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
        const Mirror_lobe shown = lobe.leaving();
        const auto shared = [&] {
            const float rim = metal::acos(metal::sqrt(1.0F - seen));
            const float away = metal::acos(metal::clamp(metal::dot(shown.axis, open), -1.0F, 1.0F));
            const float spread = metal::atan(metal::max(shown.slope(), Mirror_lobe::narrowest));
            return metal::smoothstep(-spread, spread, rim - away);
        };
        const float share = is_sheltered(shown.axis) ? shared() : 1.0F;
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

template <typename Around, typename Beneath>
struct Backed_surroundings {
    Around around;
    float3 outward;
    Beneath beneath;

    auto is_beneath(const float3 direction) const -> bool { return metal::dot(direction, outward) < 0.0F; }

    template <typename Sparkle>
    auto reflected(const Mirror_lobe lobe, const Sparkle sparkle) const -> float3 {
        const Mirror_lobe shown = lobe.leaving();
        return is_beneath(shown.axis) ? beneath(shown) : around.reflected(lobe, sparkle);
    }

    auto irradiance(const float3 normal) const -> float3 { return is_beneath(normal) ? M_PI_F * beneath(Mirror_lobe::about(normal, normal, 1.0F)) : around.irradiance(normal); }
};

template <typename Around, typename Beneath>
Backed_surroundings(Around, float3, Beneath) -> Backed_surroundings<Around, Beneath>;

// --- [SURFACES]

struct Lit_surface {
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

    [[gnu::always_inline]] static auto facing(const thread metal_surface_properties& surface, const Surface_relief relief, const Tangent_plane plane, const float3 toward, const Glints glints = {})
        -> Lit_surface {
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
        const auto detail = [&](const metal::float3x3 at, const Slope_moments slopes) {
            const auto chart = metal::float2x2(at[0] * axes, at[1] * axes) * metal::dot(geometric_normal, at[2]);
            const auto local = metal::transpose(chart) * slopes.squared_widths() * chart;
            return float3(local[0].x, local[1].y, local[0].y);
        };
        const float2 upward(1.0F, side * handedness);
        const auto base = framed(relief.base.mean);
        const auto coat = framed(relief.coat.mean);
        return {
            .surface = with<&metal_surface_properties::anisotropy, &metal_surface_properties::haze_anisotropy, &metal_surface_properties::coat_anisotropy, &metal_surface_properties::fuzz_lean>(
                surface, surface.anisotropy * upward, surface.haze_anisotropy * upward, surface.coat_anisotropy * upward, surface.fuzz_lean * upward),
            .frame = base,
            .coat_frame = coat,
            .outward = outward,
            .open = safe_normalize(basis(geometric_normal, plane.across) * (float3(1.0F, handedness, 1.0F) * relief.sky)),
            .softened = tilted_by(relief.spread_slope),
            .glints = glints,
            .seen = side > 0.0F && metal::any(relief.sky != 0.0F) ? metal::saturate(relief.visibility) : 1.0F,
            .base_slope_covariance = detail(base, relief.base),
            .coat_slope_covariance = detail(coat, relief.coat),
            .front = side > 0.0F,
        };
    }

    auto agrees(const float3 direction) const -> bool { return metal::dot(direction, frame[2]) * metal::dot(direction, outward) > 0.0F; }

    auto passage(const float3 toward, const float exterior_ior) const -> Passage {
        return {.view = toward, .ior = exterior_ior, .within = !front && surface.thin_wall < 0.5F, .walked = front, .glints = glints};
    }

    auto variance() const -> float {
        const float alpha = surface.roughness * surface.roughness;
        return metal::saturate(metal::fma(alpha, alpha, 0.5F * (base_slope_covariance.x + base_slope_covariance.y)));
    }

    auto is_clear_pane() const -> bool {
        const float covered = metal::max3(surface.coat.a, surface.fuzz.a, surface.film_weight) + surface.haze.a + surface.conductor.a;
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
