#pragma once

#include "graphics/shading/primitives.h"
#include "hash.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wold-style-cast"

static inline float drift_draw(const uint32_t field, const uint32_t knot) {
    const uint32_t word = mixed_word(mixed_word(field) ^ knot);
    const uint32_t sum = (word & 0xFFU) + (word >> 8U & 0xFFU) + (word >> 16U & 0xFFU) + (word >> 24U);
    return ((float)sum - 510.0F) / 147.8F;
}

static inline float drift_at(const uint32_t field, const uint32_t sample, const float rate, const float pace) {
    const float place = (float)sample * (pace < rate ? pace / rate : 1.0F);
    const uint32_t knot = (uint32_t)place;
    const float past = place - (float)knot;
    const float after = past * past * (3.0F - 2.0F * past);
    const float before = 1.0F - after;
    return (before * drift_draw(field, knot) + after * drift_draw(field, knot + 1U)) / __builtin_sqrtf(before * before + after * after);
}

#pragma clang diagnostic pop
