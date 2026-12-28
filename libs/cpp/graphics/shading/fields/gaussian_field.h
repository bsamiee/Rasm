#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "repeats.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [AREA]

static inline auto positive_share(const Dual<2> field, const float blend = 0.0F) -> Dual<2> {
    const float width = metal::sqrt(field.variance + (metal::length_squared(field.slope) + blend * blend) / 12.0F + FLT_MIN);
    const float standard = field.value / width;
    const float area = normal_survival(-standard);
    const float density = normal_density(standard);
    const Dual<2> deviation(width, field.curvature * (field.slope / (12.0F * width)));
    return density > 0.0F ? (field / deviation).mapped(area, density, -standard * density) : Dual<2>(area);
}

static inline auto positive_part(const Dual<2> field) -> Dual<2> {
    const float resolved = metal::length_squared(field.slope) / 12.0F;
    const float power = field.variance + resolved;
    const auto averaged = [&]() -> Dual<2> {
        const auto [share, mean, bend] = Normal_excess::of(field.value, metal::sqrt(power));
        const float energy = field.value * mean + power * share;
        const Dual<2> kept = field.mapped(mean, share, bend);
        const auto slopes = field.slope_covariance * share + Dual<2>::outer(field.slope, field.slope * (share * (1.0F - share)));
        return {kept.value, kept.slope, kept.curvature, metal::fdim(energy, mean * mean + share * share * resolved), slopes};
    };
    return power > FLT_MIN ? averaged() : max(field, 0.0F);
}

static inline auto patches(const Dual<2> field, const Dual<2> share, const float blend = 0.0F) -> Dual<2> {
    const auto bordered = [&] {
        const float quantile = normal_quantile(metal::clamp(share.value, FLT_EPSILON, 1.0F - FLT_EPSILON));
        const float rate = 1.0F / normal_density(quantile);
        const Dual<2> lifted = share.mapped(quantile, rate, quantile * rate * rate) * metal::sqrt(1.0F + blend * blend / 12.0F);
        return positive_share(field + lifted, blend);
    };
    return share.value <= 0.0F ? Dual<2>() : share.value >= 1.0F ? Dual<2>(1.0F) : bordered();
}

static inline auto change_across(const float distance, const float wavelength, const float hurst) -> float {
    const float reach = safe_div(2.0F * metal::max(distance, 0.0F), wavelength);
    return reach > 0.0F ? metal::sqrt(2.0F * -expm1(-metal::powr(reach, 2.0F * hurst))) : 0.0F;
}

// --- [DISTRIBUTIONS]

template <int N>
static inline auto ranked(const Dual<N> field) -> Dual<N> {
    const float whole = 1.0F + field.variance;
    const float inverse = metal::rsqrt(whole);
    const float standard = field.value * inverse;
    const float rate = normal_density(standard) * inverse;
    const float hidden = metal::asin(field.variance / whole) / math_tau * metal::exp(-standard * standard * whole / (whole + field.variance));
    return with<&Dual<N>::variance>(field.mapped(normal_survival(-standard), rate, -standard * rate * inverse), hidden);
}

template <int N>
static inline auto uneven(const Dual<N> field, const float deviation) -> Dual<N> {
    const float seen = metal::saturate(1.0F - field.variance);
    const float level = metal::exp(deviation * (field.value - 0.5F * deviation * seen));
    const float hidden = expm1(deviation * deviation * field.variance);
    return with<&Dual<N>::variance>(field.mapped(level, deviation * level, deviation * deviation * level), level * level * hidden);
}

template <int N>
static inline auto skewed(const Dual<N> field, const float skew) -> Dual<N> {
    constexpr float least = 0.01F;
    const auto leaning = [&] {
        const float side = 2.0F * metal::sinh(metal::asinh(0.5F * skew) / 3.0F);
        const float deviation = metal::copysign(metal::sqrt(log1p(side * side)), side);
        return (uneven(field, deviation) - 1.0F) * (1.0F / side);
    };
    return metal::abs(skew) > least ? leaning() : field;
}

MEANING("Draw from 0 to 1 that neighbors within reach share as far as coherence says, 1 for one draw to all of them")

static inline auto correlated_draw(const float own, const float2 center, const float2 reach, const float coherence, const float2 period, const uint seed, const float opened = 0.0F) -> float {
    const auto grouped = [&] {
        const Lattice_repeat repeat = Lattice_repeat::fitted(period, reach);
        const Lattice<2> lattice = Lattice<2>::at(center / repeat.pitch, int2(repeat.count));
        const float2 between = metal::saturate((lattice.local - 0.5F) / metal::max(1.0F - opened, FLT_EPSILON) + 0.5F);
        const float2 share = metal::select(smootherstep(between), float2(0.0F), repeat.count == 1.0F);
        const float4 weights = float4(1.0F - share.y, 1.0F - share.y, share.y, share.y) * float4(1.0F - share.x, share.x, 1.0F - share.x, share.x);
        const float4 samples = lanes_of<4, float>([&](const int bit) { return normal_draws(lattice.neighbor<true>(int2(bit & 1, bit >> 1)), seed).x; });
        const float local = metal::dot(weights, samples) / metal::length(weights);
        const float independent = metal::sqrt(metal::max(1.0F - coherence * coherence, 0.0F)) * normal_quantile(own);
        return normal_survival(-(coherence * local + independent));
    };
    return metal::all(reach > 0.0F) && coherence > 0.0F ? grouped() : own;
}

#endif
