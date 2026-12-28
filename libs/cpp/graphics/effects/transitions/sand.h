#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/particles/flight.h"
#include "orders.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Grain {
    float2 home;
    float2 place;
    float4 draw;
    bool flying;
};

template <typename Pictures>
struct Sand_emission {
    const shader_sand_transition& settings;
    const Pictures& pictures;
    Order_field<Pictures> order;
    float2 extent;
    uint across;
    uint index_bits;

    [[gnu::always_inline]] static auto of(const shader_sand_transition& settings, const float2 extent, const Pictures& pictures) -> Sand_emission {
        const auto cells = uint2(metal::ceil(extent / settings.grain));
        return {
            settings,
            pictures,
            Order_field<Pictures>::of(settings.order, settings.frame.seed, Transition_location{float2(0.5F), extent}, pictures),
            extent,
            cells.x,
            32U - metal::clz(cells.x * cells.y)
        };
    }

    auto key(const uint2 cell, const float priority) const -> uint { return (uint(priority * float(UINT_MAX >> index_bits)) << index_bits) | (cell.y * across + cell.x); }

    auto cell(const uint key) const -> uint2 {
        const uint index = metal::extract_bits(key, 0U, index_bits);
        return uint2(index % across, index / across);
    }

    auto loose(const float2 home) const -> float { return settings.frame.progress - settings.pour * order(Transition_location{home / extent, extent}); }

    auto grain(const uint2 cell) const -> Grain {
        constexpr float standard_gravity = 9.80665F;
        const float2 home = (float2(cell) + 0.5F) * settings.grain;
        const float4 draw = unit_draws(int4(int2(cell), 0, 0), branch(settings.frame.seed, 1U));
        const float seconds = metal::max(loose(home), 0.0F) * settings.frame.shutter.interval;
        const float drag = standard_gravity / (settings.settling * metal::mix(1.0F, 2.0F * draw.x, settings.variety));
        const float2 flown = Particle_motion<float2>{float2(0.0F), float2(0.0F)}.after(seconds, float2(0.0F, settings.gravity), drag, settings.wind).position;
        const Transition_location at{home / extent, extent};
        const auto stirred = [&] {
            const float3 place((at.point() * settings.side + flown) / settings.eddy, seconds);
            const float2 slope = gradient_noise<float4>(place, branch(settings.frame.seed, 2U)).xy;
            return settings.turbulence * seconds * float2(slope.y, -slope.x);
        };
        const float2 moved = flown + (settings.turbulence > 0.0F && seconds > 0.0F ? stirred() : float2(0.0F));
        return {home, home + moved * at.side() / settings.side, draw, seconds > 0.0F && settings.frame.progress < 1.0F - settings.clearing * draw.y};
    }
};

struct Sand_transition {
    enum : uint { least_taps = 1U, visits = 8U, slabs = 0U };

    const shader_sand_transition& settings;
    const uint* grains;

    template <typename Pictures>
    [[gnu::always_inline]] auto operator()(const Transition_location at, const Pictures pictures) const -> float4 {
        constexpr float round_from = 3.0F;
        constexpr float flattest = 0.1F;
        const auto field = Sand_emission<Pictures>::of(settings, at.extent, pictures);
        const float2 pixel = at.uv * at.extent;
        const auto stored = [&](const float2 offset) {
            const int2 place = int2(metal::floor(pixel + offset));
            return metal::all(place >= 0) && metal::all(place < int2(at.extent)) ? grains[uint(place.y) * uint(at.extent.x) + uint(place.x)] : UINT_MAX;
        };
        const uint key = stored(float2(0.0F));
        const auto flying = [&] {
            const Grain grain = field.grain(field.cell(key));
            const float2 slope = settings.grain >= round_from ? 2.0F * (pixel - grain.place) / settings.grain : 2.0F * grain.draw.zw - 1.0F;
            const float3 normal = metal::normalize(float3(slope, metal::sqrt(metal::max(1.0F - metal::length_squared(slope), flattest))));
            return lit(settings.light, pictures.first(grain.home / at.extent), normal, float3(0.0F, 0.0F, 1.0F), 1.0F, 1.0F);
        };
        const auto resting = [&] {
            constexpr uint reached = 4U;
            const float2 home = (metal::floor(pixel / settings.grain) + 0.5F) * settings.grain;
            const float2 toward = safe_normalize(settings.light.direction.xy) * settings.grain;
            const auto cast = [&] {
                return fold(Steps<reached>(), 0.0F, [&](const uint step, const float held) { return held + float(stored(toward * float(step + 1U)) != UINT_MAX) / float(reached); });
            };
            return field.loose(home) <= 0.0F ? pictures.first(at.uv) : dimmed(pictures.second(at.uv), settings.light.shadow * cast());
        };
        return key != UINT_MAX ? flying() : resting();
    }

    template <typename Shots, typename Pictures>
    [[gnu::always_inline]] auto exposed(const Shots shots, const Pictures pictures) const -> metal::float2x4 {
        return metal::float2x4((*this)(shots.at, pictures), float4(1.0F));
    }
};

#endif
