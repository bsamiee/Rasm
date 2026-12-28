#pragma once

#ifdef __METAL_VERSION__

#include "exposure.h"
#include "graphics/effects/particles/flight.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "scene.h"
#include "wipe.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Grain {
    float2 home;
    float2 place;
    float4 draw;
    bool flying;
};

template <typename Pictures>
struct Sand_emission {
    const effect_transition_scene& scene;
    const effect_transition_sand& settings;
    const Pictures& pictures;
    Wipe_field<Pictures> wipe;
    Transition_location middle;
    float width;
    uint across;
    uint index_bits;

    [[gnu::always_inline]] static auto of(const effect_transition_scene& scene, const effect_transition_sand& settings, const float2 extent, const Pictures& pictures) -> Sand_emission {
        const Transition_location middle = located(scene, {float2(0.5F), extent});
        const float width = metal::clamp(settings.grain / middle.step().y, 1.0F, float(effect_transition_limit_grain));
        const auto cells = uint2(metal::ceil(extent / width));
        return {scene, settings, pictures, Wipe_field<Pictures>::of(scene.wipe, scene.frame.seed, middle, pictures), middle, width, cells.x, 32U - metal::clz(cells.x * cells.y)};
    }

    auto at(const float2 pixel) const -> Transition_location { return with<&Transition_location::uv>(middle, pixel / middle.extent); }

    auto key(const uint2 cell, const float priority) const -> uint { return (uint(priority * float(UINT_MAX >> index_bits)) << index_bits) | (cell.y * across + cell.x); }

    auto cell(const uint key) const -> uint2 {
        const uint index = metal::extract_bits(key, 0U, index_bits);
        return uint2(index % across, index / across);
    }

    auto loose(const float2 home) const -> float { return scene.timing.progress - scene.timing.stagger * wipe(at(home)); }

    auto grain(const uint2 cell) const -> Grain {
        constexpr float standard_gravity = 9.80665F;
        const float2 home = (float2(cell) + 0.5F) * width;
        const float4 draw = unit_draws(int4(int2(cell), 0, 0), branch(scene.frame.seed, 1U));
        const float seconds = metal::max(loose(home), 0.0F) * scene.timing.seconds;
        const float drag = standard_gravity / (settings.settling * metal::mix(1.0F, 2.0F * draw.x, settings.variety));
        const float2 flown = Particle_motion<float2>{float2(0.0F), float2(0.0F)}.after(seconds, float2(0.0F, settings.gravity), drag, settings.wind).position;
        const auto stirred = [&] {
            const float3 place((at(home).point() + flown) / settings.eddy, seconds);
            const float2 slope = gradient_noise<float4>(place, branch(scene.frame.seed, 2U)).xy;
            return settings.turbulence * seconds * float2(slope.y, -slope.x);
        };
        const float2 moved = flown + (settings.turbulence > 0.0F && seconds > 0.0F ? stirred() : float2(0.0F));
        return {home, home + moved / middle.step(), draw, seconds > 0.0F && scene.timing.progress < 1.0F - settings.clearing * draw.y};
    }
};

struct Sand_transition {
    enum : uint { least_taps = 1U, visits = 8U, slabs = 0U };

    const effect_transition_scene& scene;
    const effect_transition_sand& settings;
    const uint* grains;

    template <typename Pictures>
    [[gnu::always_inline]] auto shown(const Transition_location at, const Pictures pictures) const -> float4 {
        constexpr float round_from = 3.0F;
        constexpr float flattest = 0.1F;
        const auto field = Sand_emission<Pictures>::of(scene, settings, at.extent, pictures);
        const float2 pixel = at.uv * at.extent;
        const auto stored = [&](const float2 offset) {
            const int2 place = int2(metal::floor(pixel + offset));
            return metal::all(place >= 0) && metal::all(place < int2(at.extent)) ? grains[uint(place.y) * uint(at.extent.x) + uint(place.x)] : UINT_MAX;
        };
        const uint key = stored(float2(0.0F));
        const auto flying = [&] {
            const Grain grain = field.grain(field.cell(key));
            const float2 slope = field.width >= round_from ? 2.0F * (pixel - grain.place) / field.width : 2.0F * grain.draw.zw - 1.0F;
            const float3 normal = metal::normalize(float3(slope, metal::sqrt(metal::max(1.0F - metal::length_squared(slope), flattest))));
            return lit(scene, pictures.first(grain.home / at.extent), normal, float3(0.0F, 0.0F, 1.0F), 1.0F, 1.0F);
        };
        const auto resting = [&] {
            constexpr uint reached = 4U;
            const float2 home = (metal::floor(pixel / field.width) + 0.5F) * field.width;
            const float2 toward = safe_normalize(scene.light.direction.xy) * field.width;
            const auto cast = [&] {
                return fold(Steps<reached>(), 0.0F, [&](const uint step, const float held) { return held + float(stored(toward * float(step + 1U)) != UINT_MAX) / float(reached); });
            };
            return field.loose(home) <= 0.0F ? pictures.first(at.uv) : dimmed(pictures.second(at.uv), scene.light.shadow * cast());
        };
        return key != UINT_MAX ? flying() : resting();
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Pictures>
[[gnu::always_inline]] static inline auto exposed(const effect_transition_scene&, const Sand_transition& geometry, const Exposures<Sand_transition> shots, const Pictures pictures) -> metal::float2x4 {
    return metal::float2x4(geometry.shown(shots.at, pictures), float4(1.0F));
}

#endif
