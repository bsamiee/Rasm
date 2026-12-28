#pragma once

#ifdef __METAL_VERSION__
#include "flakes.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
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

    auto is_behind(const float3 toward) const -> bool { return metal::dot(outward, toward) < 0.0F; }

    auto turned(const float3 toward) const -> Tangent_plane { return {across, down, is_behind(toward) ? -outward : outward}; }

    auto shift(const float2 slope, const float3 toward, const float index) const -> float2 {
        const float3 normal = geometric_normal();
        const float3 inside = refracted(toward, tilted(slope), index);
        return inside * dual_basis(normal) * (-1.0F / metal::max(metal::dot(inside, normal), Mirror_lobe::narrowest));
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
    float coat_depth = 0.0F;
    float4 wall = float4(0.0F);
    float wall_depth = 0.0F;
    float wall_share = 1.0F;
    float wall_from = 0.0F;
};

// --- [SURFACES]

static inline auto is_opaque(const float transmission, const float metalness, const float thin_wall) -> bool { return thin_wall < 0.5F && transmission * (1.0F - metalness) <= 0.0F; }

struct Interior {
    Medium<> medium = {};
    float asymmetry MEANING("Mean cosine by which it scatters light") = 0.0F;
};

struct Lit_surface {
    metal_surface_properties surface;
    metal::float3x3 frame;
    metal::float3x3 coat_frame;
    float3 outward;
    float3 open;
    float3 softened;
    Glints glints;
    Inner_wall inner;
    float seen;
    float3 base_slope_covariance;
    float3 coat_slope_covariance;
    bool front;
    bool walks MEANING("Light that enters is followed inside the body, as in a path tracer. Otherwise it crosses the thickness of the surface at this place");

    static constexpr constant float grazing_cosine = 0x1p-7F;
    static constexpr constant float clearest_variance = 0x1p-13F;

    [[gnu::always_inline]] static auto facing(
        const thread metal_surface_properties& surface, const Surface_relief relief, const Tangent_plane held, const float3 toward, const Glints glints = {}, const bool walks = false) -> Lit_surface {
        const Tangent_plane plane = is_opaque(surface.transmission.a, surface.conductor.a, surface.thin_wall) ? held.turned(toward) : held;
        const float pooled = surface.coat_thickness > 0.0F && relief.coat_depth > 0.0F ? relief.coat_depth / surface.coat_thickness : 1.0F;
        const float side = plane.is_behind(toward) ? -1.0F : 1.0F;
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
        const auto parted = [&]() -> Inner_wall {
            const float3 upright = side * geometric_normal;
            const float3 way = relief.wall.x * plane.across + relief.wall.y * plane.down;
            const float3 heading = safe_normalize(way);
            const float steep = metal::tan(relief.wall.z);
            const float3 inside = refracted(toward, upright, surface.ior);
            const float rate = -metal::dot(inside, heading) / metal::max(metal::dot(inside, upright), Mirror_lobe::narrowest) - side * steep;
            const float depth = safe_div(metal::length(way) + float(side < 0.0F) * surface.thickness * steep, rate, -1.0F);
            const float reached = side > 0.0F ? depth : surface.thickness - depth;
            const float deepest = walks && surface.thickness <= 0.0F ? INFINITY : surface.thickness;
            const auto mirrored = [&]() -> Inner_wall {
                const float3 face = metal::cos(relief.wall.z) * heading + metal::sin(relief.wall.z) * geometric_normal;
                const float3 ray = metal::reflect(-inside, face);
                const float fall = -metal::dot(ray, upright);
                const float3 level = surface.ior * (ray + fall * upright);
                const float rising = 1.0F - metal::length_squared(level);
                const float roughness = relief.wall.w * relief.wall.w * (walks ? 2.0F / (1.0F - 1.0F / Interface::bending(surface.ior)) : surface.ior);
                return {
                    walks ? face : safe_normalize(toward + level - metal::sqrt(metal::max(rising, 0.0F)) * upright),
                    relief.wall_share * dielectric_fresnel(metal::abs(metal::dot(inside, face)), 1.0F / surface.ior),
                    float(fall > 0.0F && (walks || rising > 0.0F)),
                    roughness * roughness
                };
            };
            return depth > 0.0F && depth < deepest && reached >= relief.wall_from && reached < relief.wall_depth ? mirrored() : Inner_wall{};
        };
        const bool holds_wall = metal::min(surface.transmission.a, relief.wall_depth) > 0.0F && metal::any(toward != 0.0F) && (side > 0.0F || !walks);
        const float2 upward(1.0F, side * handedness);
        const auto base = framed(relief.base.mean);
        const auto coat = framed(relief.coat.mean);
        return {
            .surface = with<&metal_surface_properties::anisotropy,
                &metal_surface_properties::haze_anisotropy,
                &metal_surface_properties::coat_anisotropy,
                &metal_surface_properties::fuzz_lean,
                &metal_surface_properties::haze_lean,
                &metal_surface_properties::coat>(surface,
                surface.anisotropy * upward,
                surface.haze_anisotropy * upward,
                surface.coat_anisotropy * upward,
                surface.fuzz_lean * upward,
                side * surface.haze_lean * upward,
                float4(metal::powr(surface.coat.rgb, float3(pooled)), surface.coat.a)),
            .frame = base,
            .coat_frame = coat,
            .outward = outward,
            .open = safe_normalize(basis(geometric_normal, plane.across) * (float3(1.0F, handedness, 1.0F) * relief.sky)),
            .softened = tilted_by(relief.spread_slope),
            .glints = glints,
            .inner = holds_wall ? parted() : Inner_wall{},
            .seen = side > 0.0F && metal::any(relief.sky != 0.0F) ? metal::saturate(relief.visibility) : 1.0F,
            .base_slope_covariance = detail(base, relief.base),
            .coat_slope_covariance = detail(coat, relief.coat),
            .front = side > 0.0F,
            .walks = walks,
        };
    }

    auto agrees(const float3 direction) const -> bool { return metal::dot(direction, frame[2]) * metal::dot(direction, outward) > 0.0F; }

    auto walled() const -> float { return surface.thickness > 0.0F && !walks ? 1.0F : surface.thin_wall; }

    auto is_pane() const -> bool { return walled() >= 0.5F; }

    MEANING("Whether light that leaves along a direction goes on in another medium") auto crosses(const float3 direction) const -> bool { return metal::dot(direction, outward) < 0.0F && !is_pane(); }

    MEANING("Medium it goes on in: the clear body from the front, the open from within, or the flesh under the face for a sample that enters") auto interior(const bool enters = false) const
        -> Interior {
        const Base base{surface, frame};
        return enters ? Interior{base.flesh(), surface.subsurface_radius.a} : front ? Interior{base.glass(), surface.scattering.a} : Interior{};
    }

    auto passage(const float3 toward, const float exterior_ior) const -> Passage {
        return {.view = toward, .ior = exterior_ior, .within = !front && !is_pane(), .walked = front && walks, .glints = glints, .softened = softened, .inner = inner};
    }

    auto variance() const -> float {
        const float alpha = surface.roughness * surface.roughness;
        return metal::saturate(metal::fma(alpha, alpha, 0.5F * (base_slope_covariance.x + base_slope_covariance.y)));
    }

    auto is_clear_pane() const -> bool {
        const float covered = metal::max3(surface.coat.a, surface.fuzz.a, surface.film_weight) + surface.haze.a + surface.conductor.a + inner.share;
        const float clouded = surface.thickness * metal::max3(surface.scattering.x, surface.scattering.y, surface.scattering.z);
        return covered + clouded <= 0.0F && metal::min(walled(), surface.transmission.a) >= 1.0F && variance() <= clearest_variance;
    }

    [[gnu::always_inline]] auto viewed_along(const Passage passage) const { return viewed(layered(surface, frame, coat_frame, base_slope_covariance, coat_slope_covariance), passage); }

    [[gnu::always_inline]] auto viewed_from(const float3 toward, const float exterior_ior) const { return viewed_along(passage(toward, exterior_ior)); }

    MEANING("Light a clear pane passes straight on") auto passed(const float3 direction, const float exterior_ior) const -> float3 {
        return Base{surface, frame, base_slope_covariance}.substance(passage(-direction, exterior_ior)).wall(-metal::dot(direction, frame[2])).transmitted;
    }

    MEANING("Share of the light around that reaches a place beside others like it, which hand on what they return") auto reaching(const float3 returned) const -> float3 {
        return safe_div(float3(seen), 1.0F - returned * (1.0F - seen));
    }

    template <typename Lobes, typename Around>
    [[gnu::always_inline]] auto lit(const thread Response<Lobes>& response, const Around around, const float white_luminance) const -> Seen_light {
        const metal::float2x3 colors = reflectances();
        const float3 returned = metal::saturate(colors[0] + colors[1]);
        const float3 found = reaching(returned);
        const auto opened = [&](const float3 normal) { return Mirror_lobe::lambertian(safe_normalize(metal::mix(open, normal, seen))); };
        const auto sheltered = [&](const Mirror_lobe lobe) -> Foreground {
            const Mirror_lobe shown = lobe.leaving();
            const auto parted = [&]() -> Foreground {
                const float rim = metal::acos(metal::sqrt(1.0F - seen));
                const float away = metal::acos(metal::clamp(metal::dot(shown.axis, open), -1.0F, 1.0F));
                const float3 way = safe_normalize(open - metal::dot(open, shown.axis) * shown.axis);
                const float spread = metal::atan(metal::max(metal::any(way != 0.0F) ? shown.breadth(way) : shown.slope(), Mirror_lobe::narrowest));
                const float share = metal::smoothstep(-spread, spread, rim - away);
                return {lobe, float3(share), contribution((1.0F - share) * returned * found, [&] { return around.received(opened(outward), Cosine_response{}).radiance; })};
            };
            const bool hides = seen < 1.0F && metal::dot(shown.axis, outward) > 0.0F;
            return !hides ? Foreground{lobe} : lobe.diffuse ? Foreground{opened(lobe.axis), found} : parted();
        };
        return response.lit(Occluded_surroundings{around, sheltered}) + Seen_light{safe_div(response.emitted(), float3(white_luminance)), float3(0.0F)};
    }

    template <typename Around>
    [[gnu::always_inline]] auto lit(const Around around, const float3 toward, const float exterior_ior, const float white_luminance) const -> Seen_light {
        return lit(viewed_from(toward, exterior_ior), around, white_luminance);
    }

    auto reflectances() const -> metal::float2x3 {
        const float3 opaque = metal::mix(surface.base.rgb * surface.base.a, surface.subsurface.rgb, surface.subsurface.a);
        const float3 dielectric = surface_index_reflect(surface.ior) * surface.specular.a * surface.specular.rgb;
        return {
            metal::mix(opaque, float3(1.0F), surface.transmission.a) * (1.0F - surface.conductor.a),
            metal::mix(dielectric, surface.conductor_weight * surface.conductor.rgb, surface.conductor.a) + surface.coat.a * surface_index_reflect(surface.coat_ior)
        };
    }
};

}

#endif
