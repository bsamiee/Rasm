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
    const auto followed = [&](const bool incoming) {
        const float phase = incoming ? 1.0F - at.progress : at.progress;
        const float3 travel = pictures.motion(at.uv, incoming, phase);
        const float2 site = at.uv - phase * travel.xy;
        const float2 paired = site + travel.xy;
        const auto accepted = [&] {
            const float3 back = pictures.motion(paired, !incoming);
            const float agree = 1.0F - metal::smoothstep(settings.consistency, 2.0F * settings.consistency, metal::length(travel.xy + back.xy));
            const float held = 1.0F - metal::smoothstep(0.5F * settings.longest, settings.longest, metal::max(metal::length(travel.xy), metal::length(back.xy)));
            return travel.z * back.z * agree * held * clearance(at.uv, metal::max(metal::abs(travel.xy), metal::abs(back.xy)));
        };
        const bool inside = metal::all(site == metal::saturate(site)) && metal::all(paired == metal::saturate(paired));
        return float3(site, inside && travel.z > 0.0F ? accepted() : 0.0F);
    };
    const auto changed = [&](const float2 first, const float2 second, const float share) { return crossed(scene, at, first, second, at.steps(), share, pictures); };
    const auto plain = [&] { return changed(at.uv, at.uv, arrived(scene.camera.dissolve, at.progress, at.progress)); };
    const auto guided = [&] {
        const float3 start = followed(false);
        const float3 end = followed(true);
        const float2 weights = float2(1.0F - at.progress, at.progress) * float2(start.z, end.z);
        const float mass = weights.x + weights.y;
        const auto resolved = [&] { return shading::mixed(settings.strength * metal::max(start.z, end.z), plain, [&] { return changed(start.xy, end.xy, weights.y / mass); }); };
        return mass > 0.0F ? resolved() : plain();
    };
    return settings.strength > 0.0F ? guided() : plain();
}

#endif
