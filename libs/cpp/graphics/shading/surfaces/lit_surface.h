#pragma once

#ifdef __METAL_VERSION__
#include "data/parameters/parameter.h"
#include "flakes.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/primitives.h"
#include "layers.h"
#include "lobes.h"
#include "properties.h"

namespace graphics::shading {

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

    auto is_behind(const float3 toward) const -> bool { return metal::dot(outward, toward) < 0.0F; }

    auto turned(const float3 toward) const -> Tangent_plane { return {across, down, is_behind(toward) ? -outward : outward}; }

    auto shift(const float2 slope, const float3 toward, const float index) const -> float2 {
        const float3 normal = geometric_normal();
        const metal::float2x3 axes = dual_basis(normal);
        const float3 inside = refracted(toward, safe_normalize(normal - axes * slope), index);
        return inside * axes * (-1.0F / metal::max(metal::dot(inside, normal), Mirror_lobe::narrowest));
    }
};

struct Slope_moments {
    float2 mean = float2(0.0F);
    float variance = 0.0F;
    float2 covariance = float2(0.0F);
};

struct Surface_relief {
    Slope_moments base;
    Slope_moments coat;
    float2 spread_slope = float2(0.0F);
    float2 drop_slope = float2(0.0F);
    float3 sky = float3(0.0F, 0.0F, 1.0F);
    float4 wall = float4(0.0F);
    float4 second_wall = float4(0.0F);
    float visibility = 1.0F;
    float coat_depth = 0.0F;
    float wall_depth = 0.0F;
    float wall_share = 1.0F;
    float wall_from = 0.0F;
    float second_wall_depth = 0.0F;
    float second_wall_share = 1.0F;
    float second_wall_from = 0.0F;
    float cavity = 0.0F;
    float front_glass = 0.0F;
    float drop_index = 1.0F;
};

static inline auto is_opaque(const float transmission, const float metalness, const float thin_wall) -> bool { return thin_wall < 0.5F && transmission * (1.0F - metalness) <= 0.0F; }

struct Interior {
    Medium<> medium = {};
    float asymmetry MEANING("Mean cosine by which it scatters light") = 0.0F;
};

struct Lit_surface {
    shading_surface_properties surface;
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

    [[gnu::always_inline]] static auto facing(
        const thread shading_surface_properties& surface, const Surface_relief& relief, const Tangent_plane held, const float3 toward, const Glints glints = {}, const bool walks = false)
        -> Lit_surface {
        const Tangent_plane plane = is_opaque(surface.transmission.a, surface.conductor.a, surface.thin_wall) ? held.turned(toward) : held;
        const float pooled = surface.coat_thickness > 0.0F && relief.coat_depth > 0.0F ? relief.coat_depth / surface.coat_thickness : 1.0F;
        const float side = plane.is_behind(toward) ? -1.0F : 1.0F;
        const float3 outward = side * plane.outward;
        const float3 geometric_normal = plane.geometric_normal();
        const auto axes = plane.dual_basis(geometric_normal);
        const float handedness = metal::copysign(1.0F, metal::dot(metal::cross(plane.across, plane.down), geometric_normal));
        const float lowest = metal::min(metal::dot(outward, toward), grazing_cosine);
        const auto tilted_by = [&](const float2 slope) { return side * safe_normalize(geometric_normal - axes * slope); };
        const auto framed = [&](const float2 slope) {
            const float3 tilted = tilted_by(slope);
            const float3 normal = safe_normalize(tilted + metal::fdim(grazing_cosine, metal::dot(tilted, toward)) * toward);
            const float3 mirrored = metal::reflect(-toward, normal);
            const float rise = metal::dot(mirrored, outward);
            const float3 raised = metal::sqrt(1.0F - lowest * lowest) * safe_normalize(mirrored - rise * outward) + lowest * outward;
            const metal::float3x3 upright = basis(rise < lowest ? safe_normalize(toward + raised) : normal, plane.across);
            return metal::float3x3(upright[0], side * handedness * upright[1], upright[2]);
        };
        const auto detail = [&](const metal::float3x3 at, const Slope_moments slopes) {
            const auto chart = metal::float2x2(at[0] * axes, at[1] * axes) * metal::dot(geometric_normal, at[2]);
            const auto local =
                metal::transpose(chart) * metal::float2x2(slopes.variance + slopes.covariance.x, slopes.covariance.y, slopes.covariance.y, slopes.variance - slopes.covariance.x) * chart;
            return float3(local[0].x, local[1].y, local[0].y);
        };
        const auto parted = [&]() -> Inner_wall {
            const float3 upright = side * geometric_normal;
            const bool behind = side < 0.0F;
            const float thickness = walks && surface.thickness <= 0.0F ? INFINITY : surface.thickness;
            const float index = surface.ior;
            const float3 inside = refracted(toward, upright, index);
            const auto wall = [&](const float4 field, const float from, const float depth, const float share) {
                const float3 way = field.x * plane.across + field.y * plane.down;
                const float span = metal::length(way);
                const float2 lean = bearing(field.z);
                const float3 normal = lean.x * safe_div(way, float3(span)) + lean.y * geometric_normal;
                const float distance = lean.x * span + (behind ? surface.thickness * lean.y : 0.0F);
                return Glass_wall{normal, distance, behind ? thickness - depth : from, behind ? thickness - from : depth, depth > 0.0F ? share : 0.0F, field.w};
            };
            const Glass_wall first = wall(relief.wall, relief.wall_from, relief.wall_depth, relief.wall_share);
            const Glass_wall second = wall(relief.second_wall, relief.second_wall_from, relief.second_wall_depth, relief.second_wall_share);
            const auto next = [&](const Glass_ray ray, const float end) {
                const float first_run = first.crossing(ray, upright, end, 1U);
                const float second_run = second.crossing(ray, upright, end, 2U);
                return first_run < second_run ? first.reflected(ray, first_run, index, 1U) : metal::isfinite(second_run) ? second.reflected(ray, second_run, index, 2U) : ray;
            };
            const auto through = [&](const Glass_ray ray, const float end) {
                const Glass_ray met = next(ray, end);
                return met.met != ray.met && met.met != 3U ? next(met, end) : met;
            };
            const bool separated = relief.cavity > 0.0F && relief.front_glass > 0.0F && thickness > relief.front_glass + relief.cavity;
            const float near = behind ? thickness - relief.front_glass - relief.cavity : relief.front_glass;
            const Glass_ray pane = through(Glass_ray{float3(0.0F), -inside}, separated ? near : thickness);
            const auto crossed = [&] {
                const float3 drop = tilted_by(relief.drop_slope);
                const bool wet = relief.drop_index > 1.0F && metal::any(relief.drop_slope != 0.0F);
                const Glass_ray at = pane.advanced(upright, near);
                const Glass_ray gas = wet && behind ? at.bent(upright, relief.drop_index / index).bent(drop, 1.0F / relief.drop_index, true) : at.bent(upright, 1.0F / index);
                const auto across = [&] {
                    const Glass_ray far = gas.advanced(upright, near + relief.cavity);
                    const Glass_ray entered = wet && !behind ? far.bent(drop, relief.drop_index, true).bent(upright, index / relief.drop_index) : far.bent(upright, index);
                    return through(entered, thickness);
                };
                return gas.continues(upright) ? across() : gas;
            };
            const Glass_ray ray = separated && pane.continues(upright) ? crossed() : pane;
            const float3 out = walks || !ray.continues(upright) ? ray.way : refracted(ray.way, upright, 1.0F / index);
            const float scale = walks ? 2.0F / (1.0F - 1.0F / Interface::bending(index)) : index;
            const float3 turn = (walks ? inside : toward) + out;
            return {safe_normalize(turn), ray.share, float(metal::dot(out, upright) < 0.0F), ray.variance * scale * scale, separated ? near / (thickness - relief.cavity) : 0.0F};
        };
        const bool holds_wall =
            surface.transmission.a > 0.0F && metal::max3(relief.wall_depth, relief.second_wall_depth, relief.cavity) > 0.0F && metal::any(toward != 0.0F) && (side > 0.0F || !walks);
        const auto base = framed(relief.base.mean);
        const auto coat = surface.coat.a > 0.0F ? framed(relief.coat.mean) : base;
        return {
            .surface = with<&shading_surface_properties::haze_lean, &shading_surface_properties::coat>(
                surface, side * surface.haze_lean, float4(metal::powr(surface.coat.rgb, float3(pooled)), surface.coat.a)),
            .frame = base,
            .coat_frame = coat,
            .outward = outward,
            .open = safe_normalize(basis(geometric_normal, plane.across) * (float3(1.0F, handedness, 1.0F) * relief.sky)),
            .softened = tilted_by(relief.spread_slope),
            .glints = glints,
            .inner = holds_wall ? parted() : Inner_wall{},
            .seen = side > 0.0F && metal::any(relief.sky != 0.0F) ? metal::saturate(relief.visibility) : 1.0F,
            .base_slope_covariance = detail(base, relief.base),
            .coat_slope_covariance = surface.coat.a > 0.0F ? detail(coat, relief.coat) : float3(0.0F),
            .front = side > 0.0F,
            .walks = walks,
        };
    }

    auto agrees(const float3 direction) const -> bool { return metal::dot(direction, frame[2]) * metal::dot(direction, outward) > 0.0F; }

    auto walled() const -> float { return surface.thickness > 0.0F && !walks ? 1.0F : surface.thin_wall; }

    auto is_pane() const -> bool { return walled() >= 0.5F; }

    MEANING("Whether light that leaves along a direction goes on in another medium") auto crosses(const float3 direction) const -> bool { return metal::dot(direction, outward) < 0.0F && !is_pane(); }

    MEANING("Medium it goes on in, the flesh under the face for a sample that enters") auto interior(const bool enters = false) const -> Interior {
        const Base base{surface, frame};
        return enters ? Interior{base.flesh(), surface.subsurface_radius.a} : front ? Interior{base.glass(), surface.scattering.a} : Interior{};
    }

    [[gnu::always_inline]] auto context(const float3 toward, const float exterior_ior) const -> Shading_context {
        return {.view = toward, .softened = softened, .inner = inner, .glints = glints, .ior = exterior_ior, .within = !front && !is_pane(), .walked = front && walks};
    }

    auto variance() const -> float {
        const float alpha = surface.roughness * surface.roughness;
        return metal::saturate(metal::fma(alpha, alpha, 0.5F * (base_slope_covariance.x + base_slope_covariance.y)));
    }

    auto is_clear_pane() const -> bool {
        return metal::max3(surface.coat.a, surface.fuzz.a, surface.film_weight) + surface.haze.a + surface.conductor.a + inner.share
                       + surface.thickness * metal::max3(surface.scattering.x, surface.scattering.y, surface.scattering.z)
                   <= 0.0F
               && metal::min(walled(), surface.transmission.a) >= 1.0F && variance() <= 0x1p-13F;
    }

    [[gnu::always_inline]] auto viewed_along(const Shading_context context) const { return bsdf(layered(surface, frame, coat_frame, base_slope_covariance, coat_slope_covariance), context); }

    [[gnu::always_inline]] auto viewed_from(const float3 toward, const float exterior_ior) const { return viewed_along(context(toward, exterior_ior)); }

    MEANING("Light a clear pane passes straight on") auto passed(const float3 direction, const float exterior_ior) const -> float3 {
        return Base{surface, frame, base_slope_covariance}.substance(context(-direction, exterior_ior)).wall(-metal::dot(direction, frame[2])).transmitted;
    }

    template <typename Lobes, typename Around>
    [[gnu::always_inline]] auto lit(const thread Bsdf<Lobes>& response, const Around& around, const float white_luminance) const -> Seen_light {
        const metal::float2x3 colors = reflectances();
        const float3 returned = metal::saturate(colors[0] + colors[1]);
        const float3 reaching = safe_div(float3(seen), 1.0F - returned * (1.0F - seen));
        const float rim = seen < 1.0F ? metal::acos(metal::sqrt(1.0F - seen)) : 0.0F;
        const auto opened = [&](const float3 normal) { return Mirror_lobe::lambertian(safe_normalize(metal::mix(open, normal, seen))); };
        const auto sheltered = [&](const Mirror_lobe lobe) -> Foreground {
            const Mirror_lobe shown = lobe.leaving();
            const auto parted = [&]() -> Foreground {
                const float away = metal::acos(metal::clamp(metal::dot(shown.axis, open), -1.0F, 1.0F));
                const float3 way = safe_normalize(open - metal::dot(open, shown.axis) * shown.axis);
                const float spread = metal::atan(metal::max(metal::any(way != 0.0F) ? shown.breadth(way) : shown.slope(), Mirror_lobe::narrowest));
                const float share = metal::smoothstep(-spread, spread, rim - away);
                return {lobe, float3(share), contribution((1.0F - share) * returned * reaching, [&] { return around.received(opened(outward), cosine_response()).radiance; })};
            };
            const bool hides = seen < 1.0F && metal::dot(shown.axis, outward) > 0.0F;
            return !hides ? Foreground{lobe} : lobe.diffuse ? Foreground{opened(lobe.axis), reaching} : parted();
        };
        return response.lobes.lit(sheltered_by(around, sheltered)) + Seen_light{safe_div(response.lobes.outgoing.emitted, float3(white_luminance)), float3(0.0F)};
    }

    template <typename Around>
    [[gnu::always_inline]] auto lit(const Around& around, const float3 toward, const float exterior_ior, const float white_luminance) const -> Seen_light {
        return lit(viewed_from(toward, exterior_ior), around, white_luminance);
    }

    auto reflectances() const -> metal::float2x3 {
        const float3 opaque = metal::mix(surface.base.rgb * surface.base.a, surface.subsurface.rgb, surface.subsurface.a);
        const float3 dielectric = shading_surface_index_reflect(surface.ior) * surface.specular.a * surface.specular.rgb;
        return {
            metal::mix(opaque, float3(1.0F), surface.transmission.a) * (1.0F - surface.conductor.a),
            metal::mix(dielectric, surface.conductor_weight * surface.conductor.rgb, surface.conductor.a) + surface.coat.a * shading_surface_index_reflect(surface.coat_ior)
        };
    }

private:
    struct Glass_ray {
        float3 place;
        float3 way;
        float share = 0.0F;
        float variance = 0.0F;
        uint met = 0U;

        auto continues(const float3 upright) const -> bool { return metal::dot(way, upright) < 0.0F; }

        auto advanced(const float3 upright, const float depth) const -> Glass_ray {
            return with<&Glass_ray::place>(*this, place + safe_div(depth + metal::dot(place, upright), -metal::dot(way, upright)) * way);
        }

        auto bent(const float3 normal, const float index, const bool liquid = false) const -> Glass_ray {
            return with<&Glass_ray::way, &Glass_ray::share>(*this, metal::any(way != 0.0F) ? refracted(way, normal, index) : float3(0.0F), liquid && met == 0U ? 1.0F : share);
        }
    };

    struct Glass_wall {
        float3 normal;
        float distance;
        float from;
        float to;
        float share;
        float roughness;

        auto crossing(const Glass_ray ray, const float3 upright, const float end, const uint bit) const -> float {
            const float run = share > 0.0F && (ray.met & bit) == 0U && ray.continues(upright) ? safe_div(distance - metal::dot(ray.place, normal), metal::dot(ray.way, normal), -1.0F) : -1.0F;
            const float depth = -metal::dot(ray.place + run * ray.way, upright);
            return run > 0.0F && depth >= from && depth < metal::min(to, end) ? run : INFINITY;
        }

        auto reflected(const Glass_ray ray, const float run, const float index, const uint bit) const -> Glass_ray {
            const float mirrored = share * dielectric_fresnel(metal::abs(metal::dot(ray.way, normal)), 1.0F / index);
            return {ray.place + run * ray.way, metal::reflect(ray.way, normal), ray.met == 0U ? mirrored : ray.share * mirrored, ray.variance + roughness_variance(roughness), ray.met | bit};
        }
    };
};

}

#endif
