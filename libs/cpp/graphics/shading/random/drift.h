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

static inline float drift_layer(const uint32_t field, const int64_t place, const int32_t doublings) {
#ifdef __METAL_VERSION__
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
#endif
    const uint64_t at = place < 0 ? ~(uint64_t)(-(place + 1)) : (uint64_t)place;
    const uint32_t shift = 32U - (uint32_t)doublings;
    const uint64_t span = (uint64_t)1U << shift;
    const uint32_t knot = (uint32_t)(at >> shift & 0xFFFFFFFFU);
    const uint32_t next = (uint32_t)((at >> shift) + 1U & 0xFFFFFFFFU);
    const float past = (float)(at & (span - 1U)) / (float)span;
    const float after = past * past * (3.0F - 2.0F * past);
    const float before = 1.0F - after;
    return (before * drift_draw(field, knot) + after * drift_draw(field, next)) / __builtin_sqrtf(before * before + after * after);
}

static inline float drift_at(const uint32_t field, const int32_t sample, const float rate, const float pace) {
#ifdef __METAL_VERSION__
#pragma METAL fp math_mode(safe)
#endif
    const float speed = rate < 0.0F ? -rate : rate;
    return drift_layer(field, (int64_t)sample * (int64_t)(4294967296.0F * (pace < speed ? pace / speed : 1.0F)), 0);
}

#ifndef __METAL_VERSION__

static inline packed_float2 drift_summed(const uint32_t field, const int64_t place, const int32_t layers, const float roughness, const int32_t layer) {
    const packed_float2 none = {0.0F, 0.0F};
    const packed_float2 finer = layer + 1 < layers ? drift_summed(mixed_word(field ^ 0x85EBCA77U), place, layers, roughness, layer + 1) : none;
    const packed_float2 sum = {drift_layer(field, place, layer) + roughness * finer.x, 1.0F + roughness * roughness * finer.y};
    return sum;
}

static inline float drift_layered(const uint32_t field, const int64_t place, const uint32_t layers, const float roughness) {
    const packed_float2 sum = drift_summed(field, place, (int32_t)(layers < drift_most_layers ? layers : drift_most_layers), roughness, 0);
    return layers > 0U ? sum.x / __builtin_sqrtf(sum.y) : 0.0F;
}

static inline int64_t drift_place(const double seconds, const float pace) { return (int64_t)(seconds * (double)pace * 4294967296.0); }

#endif

#pragma clang diagnostic pop
