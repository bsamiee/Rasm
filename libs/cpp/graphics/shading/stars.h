#pragma once

#include "noise.h"
#include "scatter.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_metal_star_parameters {
    rasm_metal_scatter_parameters elements;
    packed_float2 streak;
    float flight;
    float halo;
    float spikes;
    float points;
    float twinkle;
    float rate;
} rasm_metal_star_parameters;

static_assert(sizeof(rasm_metal_star_parameters) == 152U && alignof(rasm_metal_star_parameters) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
static inline auto star_glare(const float gain) -> float { return gain / (1.0F + gain); }

static inline auto star_reach(const rasm_metal_star_parameters stars, const float size, const float gain) -> float {
    constexpr float seen = 0.001F;
    const float lit = gain * star_glare(gain) / seen;
    return size * metal::clamp(2.0F * metal::max(metal::fast::powr(lit * stars.halo, 1.0F / 3.0F), metal::fast::sqrt(lit * stars.spikes)), 3.5F, 64.0F);
}

static inline auto star_smear(const rasm_metal_star_parameters stars, const float2 at, const Scatter_lattice lattice) -> float2 {
    return float2(stars.streak) * metal::fast::exp2(stars.elements.parallax * lattice.depth) + at * (lattice.approach * stars.flight);
}

template <typename Tint>
[[gnu::always_inline]] static inline auto star_shine(
    const rasm_metal_star_parameters stars, const Scattered star, const float2 offset, const Scatter_lattice lattice, const Tint tint) -> float3 {
    const float reach = metal::min(star_reach(stars, star.size, star.gain), 2.0F * lattice.cell);
    const float2 smear = star_smear(stars, star.site + offset, lattice);
    const float2 trail = smear * metal::min(1.0F, safe_div(2.0F * lattice.cell - reach, metal::length(smear), 1.0F));
    const float2 apart = segment_offset(offset, -trail, float2(0.0F)) / star.size;
    const float squared = metal::length_squared(apart);
    const float edge = metal::saturate(1.0F - squared * (star.size * star.size) / (reach * reach));
    const float fall = 1.0F / (1.0F + 0.25F * squared);
    const auto spiked = [&]() -> float {
        const float sector = math_tau / stars.points;
        const float angle = metal::precise::atan2(apart.y, apart.x);
        const float across = metal::fast::sqrt(squared) * metal::sin(angle - sector * metal::rint(angle / sector));
        return stars.spikes * fall * metal::fast::exp(-across * across);
    };
    const auto wavered = [&]() -> float3 {
        const float3 phase = stars.rate * stars.elements.time + 64.0F * star.draw.y + float3(0.0F, 0.17F, 0.31F);
        return metal::fast::exp2(stars.twinkle * float3(gradient_noise(phase.x, star.key), gradient_noise(phase.y, star.key), gradient_noise(phase.z, star.key)));
    };
    const float glare = stars.halo * fall * metal::fast::sqrt(fall) + (stars.spikes > 0.0F ? spiked() : 0.0F);
    const float spread = metal::fast::exp(-0.5F * squared) + star_glare(star.gain) * glare;
    const float drawn = star.gain * star.share / (1.0F + metal::length(trail) / (star.size * metal::fast::sqrt(math_tau)));
    return tint(star.draw.x) * (stars.twinkle == 0.0F ? float3(1.0F) : wavered()) * (drawn * edge * edge * spread);
}

template <typename Read, typename Tint>
[[gnu::always_inline]] static inline auto star_light(const rasm_metal_star_parameters stars, const float2 at, const float pixel, const Read read, const Tint tint) -> float3 {
    const auto reach = [&](const float size, const float gain, const Scatter_lattice lattice) {
        return metal::min(star_reach(stars, size, gain) + metal::length(star_smear(stars, at, lattice)), 2.0F * lattice.cell);
    };
    const auto lit = [&](const float3 held, const Scattered star, const float2 offset, const Scatter_lattice lattice) { return held + star_shine(stars, star, offset, lattice, tint); };
    return scatter_fold(stars.elements, at, reach, 0.6F * pixel, read, float3(0.0F), lit);
}
#endif
