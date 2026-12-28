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

MEANING("Level a wandering value has at a place in 2^-32 of a turn, in standard deviations about 0. Each layer turns lacunarity times as fast as the one before it, from 1 to 8 and rounded to "
        "2^-16, and reaches roughness times as far") static inline float
drift_layered(const uint32_t field, const int64_t place, const uint32_t layers, const float roughness, const float lacunarity) {
#ifdef __METAL_VERSION__
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
#endif
    const int64_t steps = (int64_t)(lacunarity * 65536.0F);
    int64_t whole = place >> 32;
    int64_t share = place - whole * 4294967296;
    uint32_t key = field;
    float level = 0.0F;
    float power = 0.0F;
    float weight = 1.0F;
    for (uint32_t layer = 0U; layer < 16U && layer < layers; layer++) {
        const uint32_t knot = (uint32_t)(whole & 0xFFFFFFFFU);
        const uint32_t next = (uint32_t)((whole + 1) & 0xFFFFFFFFU);
        const float past = (float)share / 4294967296.0F;
        const float after = past * past * (3.0F - 2.0F * past);
        const float before = 1.0F - after;
        level += weight * ((before * drift_draw(key, knot) + after * drift_draw(key, next)) / __builtin_sqrtf(before * before + after * after));
        power += weight * weight;
        weight *= roughness;
        key = mixed_word(key ^ 0x85EBCA77U);
        const int64_t turned = whole * steps;
        const int64_t carried = (turned & 0xFFFFU) * 65536 + (share * steps >> 16);
        whole = (((turned >> 16) + (carried >> 32) + 0x80000000U) & 0xFFFFFFFFU) - 0x80000000U;
        share = carried & 0xFFFFFFFFU;
    }
    return layers > 0U ? level / __builtin_sqrtf(power) : 0.0F;
}

MEANING("The same for a sample of a signal, as a frame of film, turned at a pace against the rate of its samples") static inline float drift_at(
    const uint32_t field, const int32_t sample, const float rate, const float pace) {
#ifdef __METAL_VERSION__
#pragma METAL fp math_mode(safe)
#endif
    const float speed = rate < 0.0F ? -rate : rate;
    return drift_layered(field, (int64_t)sample * (int64_t)(4294967296.0F * (pace < speed ? pace / speed : 1.0F)), 1U, 0.0F, 2.0F);
}

#ifndef __METAL_VERSION__

MEANING("Place of a moment in the turns of that wandering") static inline int64_t drift_place(const double seconds, const float pace) { return (int64_t)(seconds * (double)pace * 4294967296.0); }

#endif

#pragma clang diagnostic pop
