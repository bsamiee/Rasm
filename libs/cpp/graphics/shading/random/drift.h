#pragma once

#include "graphics/shading/primitives.h"
#include "hash.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { drift_most_layers = 16 };

// --- [OPERATIONS] ----------------------------------------------------------------------

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wold-style-cast"

static inline float drift_draw(const uint32_t field, const uint32_t knot) {
    const uint32_t word = mixed_word(mixed_word(field ^ 0x9E3779B9U) ^ knot);
    const uint32_t sum = (word & 0xFFU) + (word >> 8U & 0xFFU) + (word >> 16U & 0xFFU) + (word >> 24U);
    return ((float)sum - 510.0F) / 147.8F;
}

MEANING("Level a wandering value has at a place in 2^-32 of a turn, in standard deviations about 0. Each layer turns twice as fast as the one before it and reaches roughness times as "
        "far") static inline float
drift_layered(const uint32_t field, const int64_t place, const uint32_t layers, const float roughness) {
#ifdef __METAL_VERSION__
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
#endif
    const uint64_t at = place < 0 ? ~(uint64_t)(-(place + 1)) : (uint64_t)place;
    uint32_t key = field;
    float level = 0.0F;
    float power = 0.0F;
    float weight = 1.0F;
    for (uint32_t layer = 0U; layer < 16U && layer < layers; layer++) {
        const uint32_t shift = 32U - layer;
        const uint64_t span = (uint64_t)1U << shift;
        const uint32_t knot = (uint32_t)(at >> shift & 0xFFFFFFFFU);
        const uint32_t next = (uint32_t)((at >> shift) + 1U & 0xFFFFFFFFU);
        const float past = (float)(at & (span - 1U)) / (float)span;
        const float after = past * past * (3.0F - 2.0F * past);
        const float before = 1.0F - after;
        level += weight * ((before * drift_draw(key, knot) + after * drift_draw(key, next)) / __builtin_sqrtf(before * before + after * after));
        power += weight * weight;
        weight *= roughness;
        key = mixed_word(key ^ 0x85EBCA77U);
    }
    return layers > 0U ? level / __builtin_sqrtf(power) : 0.0F;
}

MEANING("The same for a sample of a signal, as a frame of film, turned at a pace against the rate of its samples") static inline float drift_at(
    const uint32_t field, const int32_t sample, const float rate, const float pace) {
#ifdef __METAL_VERSION__
#pragma METAL fp math_mode(safe)
#endif
    const float speed = rate < 0.0F ? -rate : rate;
    return drift_layered(field, (int64_t)sample * (int64_t)(4294967296.0F * (pace < speed ? pace / speed : 1.0F)), 1U, 0.0F);
}

#ifndef __METAL_VERSION__

MEANING("Place of a moment in the turns of that wandering") static inline int64_t drift_place(const double seconds, const float pace) { return (int64_t)(seconds * (double)pace * 4294967296.0); }

#endif

#pragma clang diagnostic pop
