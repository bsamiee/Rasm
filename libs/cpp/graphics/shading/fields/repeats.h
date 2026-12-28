#pragma once

#include "graphics/shading/parameter.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Pattern_repeat {
    float count MEANING("Whole times the pattern fits the length at the nearest distance that closes it, 0 where the length is open or nothing repeats");
    float distance MEANING("That nearest distance in meters, the stated one where the count is 0");
    float shorter MEANING("Longest length up to this one that holds the stated distance whole times, 0 for none");
    float longer MEANING("Shortest length from this one on that holds it whole times. Both are this length where the stated distance already closes it");
} Pattern_repeat;

static_assert(sizeof(Pattern_repeat) == 16U && alignof(Pattern_repeat) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline float pattern_repeat_count(const float times, const float whole) {
    const float count = (times - whole) * (2.0F * whole + 1.0F) > whole ? whole + 1.0F : whole;
    return count < 0x1p24F ? count : 0x1p24F;
}

#ifndef __METAL_VERSION__

static inline Pattern_repeat pattern_repeat_fitted(const float length, const float distance) {
    const float times = length > 0.0F && distance > 0.0F ? length / distance : 0.0F;
    const float whole = __builtin_floorf(times);
    const float count = pattern_repeat_count(times, whole);
    const float held = count > 0.0F ? length : 0.0F;
    const bool closes = __builtin_fabsf(times - count) <= times * 0x1p-20F;
    const Pattern_repeat fitted = {count, count > 0.0F ? length / count : distance, closes ? held : whole * distance, closes ? held : (whole + 1.0F) * distance};
    return fitted;
}

#else

struct Lattice_repeat {
    float2 count;
    float2 pitch;

    static auto fitted(const float2 period, const float2 pitch, const float2 unit = float2(1.0F)) -> Lattice_repeat {
        const float2 module = pitch * unit;
        const float2 times = metal::select(float2(0.0F), safe_div(period, module), period > 0.0F && module > 0.0F);
        const float2 whole = metal::floor(times);
        const float2 count = unit * float2(pattern_repeat_count(times.x, whole.x), pattern_repeat_count(times.y, whole.y));
        return {count, metal::select(pitch, period / metal::max(count, 1.0F), count > 0.0F)};
    }

    auto wrapped(const float2 index) const -> float2 { return metal::select(index, index - count * metal::floor(index / metal::max(count, 1.0F)), count > 0.0F); }

    auto key(const float2 index, const uint field, const uint stream) const -> uint4 { return pcg(uint4(as_type<uint2>(int2(wrapped(index))), field, stream)); }
};

#endif
