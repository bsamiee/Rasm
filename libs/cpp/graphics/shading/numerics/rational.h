#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Monomial {
    float factor;
    uchar3 powers;
};

template <uint Above, uint Below>
struct Rational {
    Monomial above[Above];
    Monomial below[Below];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <uint Terms>
static inline auto polynomial(const constant Monomial (&terms)[Terms], const float3 at) -> float {
    const float3 squared = at * at;
    const float3 fourth = squared * squared;
    return fold(Steps<Terms>(), 0.0F, [&](const uint index, const float sum) {
        const uchar3 powers = terms[index].powers;
        const float3 raised = metal::select(1.0F, at, (powers & 1U) != 0U) * metal::select(1.0F, squared, (powers & 2U) != 0U) * metal::select(1.0F, fourth, (powers & 4U) != 0U);
        return metal::fma(terms[index].factor, raised.x * raised.y * raised.z, sum);
    });
}

template <uint Above, uint Below>
static inline auto rational(const constant Rational<Above, Below>& fit, const float3 at) -> float {
    return metal::saturate(polynomial(fit.above, at) / (polynomial(fit.below, at) + FLT_MIN));
}

#endif
