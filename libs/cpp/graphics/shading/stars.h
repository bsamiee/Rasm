#pragma once

#include "noise.h"
#include "scatter.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct metal_star_parameters {
    metal_scatter_parameters elements;
    packed_float2 streak;
    float flight;
    float halo;
    float spikes;
    float points;
    float twinkle;
    float rate;
} metal_star_parameters;

static_assert(sizeof(metal_star_parameters) == 152U && alignof(metal_star_parameters) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
static inline auto star_glare(const float gain) -> float { return gain / (1.0F + gain); }

static inline auto star_reach(const metal_star_parameters stars, const float size, const float gain) -> float {
    constexpr float seen = 0.001F;
    const float lit = gain * star_glare(gain) / seen;
    return size * metal::clamp(2.0F * metal::max(metal::fast::powr(metal::max(lit * stars.halo, 0.0F), 1.0F / 3.0F), metal::fast::sqrt(metal::max(lit * stars.spikes, 0.0F))), 3.5F, 64.0F);
}

static inline auto star_smear(const metal_star_parameters stars, const float2 at, const Scatter_lattice lattice) -> float2 {
    return float2(stars.streak) * metal::fast::exp2(stars.elements.parallax * lattice.depth) + at * (lattice.approach * stars.flight);
}

template <typename Read, typename Tint>
[[gnu::always_inline]] static inline auto star_light(const metal_star_parameters stars, const float2 at, const float pixel, const Read read, const Tint tint) -> float3 {
    const auto reach = [&](const float size, const float gain, const Scatter_lattice lattice) {
        const float bound = 2.0F * lattice.cell;
        const float motion = metal::length(star_smear(stars, at, lattice)) + bound * metal::abs(lattice.approach * stars.flight);
        return metal::min(star_reach(stars, size, gain) + motion, bound);
    };
    const auto lit = [&](const float3 held, const Scattered star, const float2 offset, const Scatter_lattice lattice) __attribute__((always_inline)) {
        const float radius = metal::min(star_reach(stars, star.size, star.gain), 2.0F * lattice.cell);
        const float2 smear = star_smear(stars, star.site, lattice);
        const float length = metal::length(smear);
        const float trail = metal::min(length, 2.0F * lattice.cell - radius);
        const float2 delta = trail > 0.0F ? segment_offset(offset, -smear * (trail / length), float2(0.0F)) : offset;
        const float distance = metal::length_squared(delta);
        const auto shine = [&]() __attribute__((always_inline)) {
            const float squared = distance / (star.size * star.size);
            const float edge = 1.0F - distance / (radius * radius);
            const float fall = 1.0F / (1.0F + 0.25F * squared);
            const auto spikes = [&] {
                const float sector = math_tau / stars.points;
                const float angle = metal::precise::atan2(delta.y, delta.x);
                const float across = metal::fast::sqrt(squared) * metal::sin(angle - sector * metal::rint(angle / sector));
                return stars.spikes * metal::fast::exp(-across * across);
            };
            const auto twinkled = [&] {
                const float3 phase = stars.rate * stars.elements.time + 64.0F * star.draw.y + float3(0.0F, 0.17F, 0.31F);
                const float3 noise = float3(gradient_noise(phase.x, star.key), gradient_noise(phase.y, star.key), gradient_noise(phase.z, star.key));
                return metal::fast::exp2(stars.twinkle * noise);
            };
            const float rays = stars.spikes > 0.0F && stars.points > 0.0F ? spikes() : 0.0F;
            const float glare = fall * (stars.halo * metal::fast::sqrt(fall) + rays);
            const float spread = metal::fast::exp(-0.5F * squared) + star_glare(star.gain) * glare;
            const float light = star.gain * star.share / (1.0F + trail / (star.size * metal::fast::sqrt(math_tau)));
            const float3 color = tint(star.draw.x) * (stars.twinkle == 0.0F ? float3(1.0F) : twinkled());
            return color * (light * edge * edge * spread);
        };
        return distance < radius * radius && star.gain > 0.0F ? held + shine() : held;
    };
    return scatter_fold(stars.elements, at, reach, 0.6F * pixel, read, float3(0.0F), lit);
}
#endif
