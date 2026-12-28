#pragma once

#ifdef __METAL_VERSION__

#include "exposure.h"
#include "fronts.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/lobes.h"
#include "scene.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Pictures>
[[gnu::always_inline]] static inline auto drawn(const effect_transition_scene& scene, const effect_transition_morph& settings, const Transition_location at, const Pictures pictures) -> float4 {
    const auto plain = [&] { return dissolved(pictures, at.uv, at.uv, arrived(scene.camera.dissolve, at.progress, at.progress)); };
    const auto guided = [&] {
        const auto follows = [&](const float phase, const auto velocity, const auto reverse) {
            const auto inside = [](const float2 uv) { return metal::all(uv >= 0.0F && uv <= 1.0F); };
            const auto shift = [&](const float2 uv) { return inside(uv) ? velocity(uv) : float2(NAN); };
            const float2 site = fold(Steps<3U>(), at.uv, [&](const uint, const float2 uv) { return at.uv - phase * shift(uv); }, inside);
            const float2 travel = shift(site);
            const float2 paired = site + travel;
            const auto accepted = [&] {
                const float2 back = reverse(paired);
                const float inconsistency = metal::length(travel + back);
                const float projected = metal::distance(site + phase * travel, at.uv);
                const float agree = 1.0F - metal::smoothstep(settings.consistency, 2.0F * settings.consistency, metal::max(inconsistency, projected));
                const float held = 1.0F - metal::smoothstep(0.5F * settings.longest, settings.longest, metal::max(metal::length(travel), metal::length(back)));
                const float edge = clearance(at.uv, metal::max(metal::abs(travel), metal::abs(back)));
                return present(back) ? agree * held * edge : 0.0F;
            };
            return float3(site, inside(paired) && present(travel) ? accepted() : 0.0F);
        };
        const auto forward = [&](const float2 point) { return pictures.motion(point).xy; };
        const auto backward = [&](const float2 point) { return pictures.returning(point).xy; };
        const float3 start = follows(at.progress, forward, backward);
        const float3 end = follows(1.0F - at.progress, backward, forward);
        const float2 balance = float2(1.0F - at.progress, at.progress);
        const float2 weights = balance * float2(start.z, end.z);
        const float mass = weights.x + weights.y;
        const auto resolved = [&] {
            const float trust = metal::saturate(settings.strength * pictures.trust(at.uv)) * metal::max(start.z, end.z);
            return shading::mixed(trust, plain, [&] {
                const auto front = [&] { return pictures.first(start.xy); };
                const auto back = [&] { return pictures.second(end.xy); };
                return shading::mixed(weights.y / mass, front, back);
            });
        };
        return mass > 0.0F ? resolved() : plain();
    };
    return settings.strength > 0.0F ? guided() : plain();
}

#endif
