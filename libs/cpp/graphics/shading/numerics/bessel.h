#pragma once

#ifdef __METAL_VERSION__
#include "../dual.h"
#include "../primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <uint Order>
static inline auto bessel(const float argument) -> float {
    constexpr int terms = 16;
    constexpr int waves = terms / 2;
    constexpr float rank = float(Order);
    const float squared = 0.25F * argument * argument;
    const auto near = [&] {
        const float leading = unrolled<0, int(Order)>(1.0F, [&](const int index, const float held) { return held * argument * (0.5F / float(index + 1)); });
        return leading * unrolled<0, terms>(1.0F, [&](const int index, const float held) {
            const float power = float(terms - index);
            return 1.0F - squared * held * (1.0F / (power * (power + rank)));
        });
    };
    const auto far = [&] {
        const float inverse = 1.0F / metal::abs(argument);
        const float2 wave = unrolled<0, waves>(float2(1.0F, 0.0F), [&](const int index, const float2 held) {
            const float power = float(waves - index);
            const float odd = 2.0F * power - 1.0F;
            return float2(1.0F, 0.0F) + inverse * ((4.0F * rank * rank - odd * odd) / (8.0F * power)) * float2(-held.y, held.x);
        });
        const float2 turn = bearing(metal::abs(argument) - (0.5F * rank + 0.25F) * M_PI_F);
        return (Order % 2U == 1U ? metal::copysign(1.0F, argument) : 1.0F) * metal::sqrt(M_2_PI_F * inverse) * (wave.x * turn.x - wave.y * turn.y);
    };
    return metal::abs(argument) < 0.5F * float(terms) ? near() : far();
}

static inline auto bessel(const uint order, const float argument) -> float {
    return chosen<0U, 1U, 2U, 3U, 4U>(order, [&](const auto known) { return bessel<decltype(known)::value>(argument); });
}

#endif
