#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [AREA]

static inline auto positive_share(const Dual<2> field, const float blend = 0.0F) -> Dual<2> {
    constexpr float densest = 0.5F * M_2_SQRTPI_F * M_SQRT1_2_F;
    const float width = metal::sqrt(field.variance + (metal::length_squared(field.slope) + blend * blend) / 12.0F + FLT_MIN);
    const float standard = field.value / width;
    const float area = normal_survival(-standard);
    const float density = densest * metal::exp(-0.5F * standard * standard);
    const Dual<2> deviation(width, field.curvature * (field.slope / (12.0F * width)));
    return density > 0.0F ? (field / deviation).mapped(area, density, -standard * density) : Dual<2>(area);
}

static inline auto patches(const Dual<2> field, const Dual<2> share, const float blend = 0.0F) -> Dual<2> {
    const auto bordered = [&] {
        const float quantile = normal_quantile(metal::clamp(share.value, FLT_EPSILON, 1.0F - FLT_EPSILON));
        const float rate = metal::sqrt(math_tau) * metal::exp(0.5F * quantile * quantile);
        const Dual<2> lifted = share.mapped(quantile, rate, quantile * rate * rate) * metal::sqrt(1.0F + blend * blend / 12.0F);
        return positive_share(field + lifted, blend);
    };
    return share.value <= 0.0F ? Dual<2>() : share.value >= 1.0F ? Dual<2>(1.0F) : bordered();
}

static inline auto change_across(const float distance, const float wavelength, const float hurst) -> float {
    const float reach = safe_div(2.0F * metal::max(distance, 0.0F), wavelength);
    return reach > 0.0F ? metal::sqrt(2.0F * (1.0F - metal::exp(-metal::powr(reach, 2.0F * hurst)))) : 0.0F;
}

// --- [DISTRIBUTIONS]

template <int N>
static inline auto ranked(const Dual<N> field) -> Dual<N> {
    constexpr float densest = 0.5F * M_2_SQRTPI_F * M_SQRT1_2_F;
    const float whole = 1.0F + field.variance;
    const float inverse = metal::rsqrt(whole);
    const float standard = field.value * inverse;
    const float rate = densest * metal::exp(-0.5F * standard * standard) * inverse;
    const float hidden = metal::asin(field.variance / whole) / math_tau * metal::exp(-standard * standard * whole / (whole + field.variance));
    return with<&Dual<N>::variance>(field.mapped(normal_survival(-standard), rate, -standard * rate * inverse), hidden);
}

template <int N>
static inline auto uneven(const Dual<N> field, const float deviation) -> Dual<N> {
    const float seen = metal::saturate(1.0F - field.variance);
    const float level = metal::exp(deviation * (field.value - 0.5F * deviation * seen));
    const float hidden = metal::exp(deviation * deviation * field.variance) - 1.0F;
    return with<&Dual<N>::variance>(field.mapped(level, deviation * level, deviation * deviation * level), level * level * hidden);
}

template <int N>
static inline auto skewed(const Dual<N> field, const float skew) -> Dual<N> {
    constexpr float least = 0.01F;
    const auto leaning = [&] {
        const float side = 2.0F * metal::sinh(metal::asinh(0.5F * skew) / 3.0F);
        const float deviation = metal::copysign(metal::sqrt(metal::log(1.0F + side * side)), side);
        return (uneven(field, deviation) - 1.0F) * (1.0F / side);
    };
    return metal::abs(skew) > least ? leaning() : field;
}

#endif
