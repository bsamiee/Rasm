#pragma once

#include "../primitives.h"

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto bessel(const uint order, const float argument) -> float {
    constexpr uint highest = 8U;
    constexpr uint terms = 16U;
    constexpr float near = 0.5F * float(terms);
    const float rank = float(order);
    const float half_argument = 0.5F * argument;
    const auto series = [&] {
        const float leading = fold(Steps<highest>(order), 1.0F, [&](const uint index, const float held) { return held * half_argument / float(index + 1U); });
        return leading * fold(Steps<terms>(), 1.0F, [&](const uint index, const float held) {
            const float power = float(terms - index);
            return 1.0F - half_argument * half_argument * held / (power * (power + rank));
        });
    };
    const auto waves = [&] {
        const float distance = metal::abs(argument);
        const float2 wave = fold(Steps<terms / 2U>(), float2(1.0F, 0.0F), [&](const uint index, const float2 held) {
            const float power = float(terms / 2U - index);
            const float odd = 2.0F * power - 1.0F;
            return float2(1.0F, 0.0F) + (4.0F * rank * rank - odd * odd) / (8.0F * power * distance) * float2(-held.y, held.x);
        });
        const float2 turn = bearing(distance - (0.5F * rank + 0.25F) * M_PI_F);
        return ((order & 1U) != 0U ? metal::copysign(1.0F, argument) : 1.0F) * metal::sqrt(M_2_PI_F / distance) * (wave.x * turn.x - wave.y * turn.y);
    };
    return metal::abs(argument) < near ? series() : waves();
}

#endif
