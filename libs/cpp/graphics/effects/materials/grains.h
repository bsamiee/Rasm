#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/field.h"

static inline auto disc_integral(const float2 delta, const float radius, const float aperture) -> float3 {
    const float distance = metal::length(delta);
    const float edge = distance - radius;
    const auto overlap = [&] {
        const float ratio = radius / aperture;
        const auto segment = [](const float cosine, const float sine) {
            const float angle = metal::precise::atan2(sine, cosine);
            const float square = angle * angle;
            return angle < 0.25F ? angle * square * (2.0F / 3.0F - square * (2.0F / 15.0F - square * (4.0F / 315.0F))) : angle - cosine * sine;
        };
        const float cut = metal::clamp(0.5F * (edge / aperture * (1.0F + radius / distance) + aperture / distance), -1.0F, 1.0F);
        const float chord = metal::sqrt((1.0F - cut) * (1.0F + cut));
        const float aperture_segment = segment(cut, chord);
        const float disc_segment = ratio * (ratio * segment((distance - cut * aperture) / radius, chord / ratio));
        const float span = distance / aperture;
        const float second = 0.5F * disc_segment + ((0.5F + span * span) * aperture_segment - span * chord * chord * chord) / (ratio * ratio);
        const float area = metal::saturate((disc_segment + aperture_segment) * M_1_PI_F);
        return float3(area, aperture_segment * M_1_PI_F, metal::clamp(second * M_1_PI_F, 0.0F, area));
    };
    return radius <= 0.0F || edge >= aperture ? float3(0.0F)
           : edge <= -aperture                ? float3(1.0F, 1.0F, (metal::length_squared(delta) + 0.5F * aperture * aperture) / (radius * radius))
           : distance + radius <= aperture    ? float3(1.0F, 0.0F, 0.5F) * (radius / aperture) * (radius / aperture)
                                              : overlap();
}

static inline auto uniform_mean_square(const float2 range) -> float { return (metal::dot(range, range) + range.x * range.y) / 3.0F; }

static inline auto disc_bowl(const float2 delta, const float radius, const float aperture) -> float3 {
    const float3 moment = disc_integral(delta, radius, aperture);
    const float2 slope = safe_div(delta * moment.y, float2(radius));
    return float3(moment.x, moment.x - moment.z, 2.0F * metal::max(0.0F, moment.z - metal::length_squared(slope)));
}

template <typename Value, typename Sample, uint... Tap>
static inline auto disc_population(const float2 point, const float aperture, const Value average, const Sample sample, metal::integer_sequence<uint, Tap...>) -> Value {
    const float resolved = 1.0F - metal::smoothstep(0.5F, 1.0F, aperture);
    const auto gathered = [&] {
        const float2 cell = metal::floor(point);
        const float2 local = point - cell;
        const auto tap = [&](const uint index) {
            const float2 offset = float2(index % 3U, index / 3U) - 1.0F;
            const float2 position = local - offset;
            const float2 outside = metal::max(metal::max(-position, position - 1.0F), 0.0F);
            return metal::length_squared(outside) <= aperture * aperture ? sample(cell + offset, position) : Value{};
        };
        return (... + tap(Tap));
    };
    return resolved > 0.0F ? gathered() * resolved + average * (1.0F - resolved) : average;
}

template <typename Value, typename Sample>
static inline auto disc_population(const float2 point, const float aperture, const Value average, const Sample sample) -> Value {
    return disc_population(point, aperture, average, sample, metal::make_integer_sequence<uint, 9>{});
}

#endif
