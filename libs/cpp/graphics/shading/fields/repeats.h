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

static inline float pattern_repeat_divisor(const float longer, const float shorter, const float least) {
    const float rest = __builtin_fabsf(__builtin_remainderf(longer, shorter));
    return rest > least ? pattern_repeat_divisor(shorter, rest, least) : shorter;
}

static inline float pattern_repeat_common(const float first, const float second) {
    return first > 0.0F && second > 0.0F ? first / pattern_repeat_divisor(first, second, (first + second) * 0x1p-20F) * second : first > second ? first : second;
}

#else

struct Pattern_period {
    float2 length;
    float stretch;

    Pattern_period(const float2 span = 0.0F, const float most = 1.0F)
        : length(span), stretch(most) {}
};

struct Lattice_repeat {
    float2 count;
    float2 pitch;

    static auto fitted(const Pattern_period period, const float2 pitch, const float2 unit = float2(1.0F)) -> Lattice_repeat {
        const float2 module = pitch * unit;
        const float2 times = metal::select(float2(0.0F), safe_div(period.length, module), period.length > 0.0F && module > 0.0F);
        const float2 whole = metal::floor(times);
        const float2 nearest(pattern_repeat_count(times.x, whole.x), pattern_repeat_count(times.y, whole.y));
        const bool2 closes = metal::abs(times / metal::max(nearest, 1.0F) - 1.0F) <= period.stretch + 0x1p-20F;
        const float2 count = unit * metal::select(float2(0.0F), nearest, closes);
        return {count, metal::select(pitch, period.length / metal::max(count, 1.0F), count > 0.0F)};
    }

    auto wrapped(const float2 index) const -> float2 { return metal::select(index, index - count * metal::floor(index / metal::max(count, 1.0F)), count > 0.0F); }

    auto key(const float2 index, const uint field, const uint stream) const -> uint4 { return pcg(uint4(as_type<uint2>(int2(wrapped(index))), field, stream)); }
};

struct Repeating_lattice {
    metal::float2x2 cell;
    metal::array<int2, 2> steps;

    auto finer(const int generation) const -> Repeating_lattice { return {cell * metal::ldexp(1.0F, -generation), {{steps[0] * (1 << generation), steps[1] * (1 << generation)}}}; }

    auto wrapped(const int2 site) const -> int2 {
        const auto wedge = [](const int2 a, const int2 b) { return long(a.x) * long(b.y) - long(a.y) * long(b.x); };
        const int2 right = metal::any(steps[0] != 0) ? steps[0] : int2(steps[1].y, -steps[1].x);
        const int2 down = metal::any(steps[1] != 0) ? steps[1] : int2(-steps[0].y, steps[0].x);
        const long area = wedge(right, down);
        const auto turns = [&](const long share) {
            const long whole = share / area;
            const bool past = share != whole * area && (share < 0) != (area < 0);
            return int(whole) - int(past);
        };
        return area != 0 ? site - steps[0] * turns(wedge(site, down)) - steps[1] * turns(wedge(right, site)) : site;
    }
};

static inline auto repeating(const metal::float2x2 cell, const float2 period) -> Repeating_lattice {
    struct Fit {
        metal::float2x2 steps;
        metal::float2x2 strain;
        float change;
    };

    const auto inverse = [](const metal::float2x2 held) { return metal::float2x2(float2(held[1].y, -held[0].y), float2(-held[1].x, held[0].x)) * (1.0F / metal::determinant(held)); };
    const bool2 closes = period > 0.0F;
    const auto fitted = [&] {
        const metal::float2x2 places = inverse(cell);
        const metal::float2x2 wanted(places[0] * period.x, places[1] * period.y);
        return fold(Steps<16U>(), Fit{metal::float2x2(1.0F), metal::float2x2(0.0F), INFINITY}, [&](const uint index, const Fit best) {
            const auto whole = [&](const int axis) {
                const float2 low = metal::floor(wanted[axis]);
                const uint2 above = (uint2(index) >> (2U * uint(axis) + uint2(0U, 1U))) & 1U;
                return low + metal::select(float2(0.0F), float2(above), wanted[axis] > low);
            };
            const float2 right = whole(0);
            const float2 down = whole(1);
            const metal::float2x2 steps(closes.x ? right : float2(down.y, -down.x), closes.y ? down : float2(-right.y, right.x));
            const metal::float2x2 rest(closes.x ? wanted[0] - right : float2(0.0F), closes.y ? wanted[1] - down : float2(0.0F));
            const metal::float2x2 strain = rest * inverse(steps);
            const float change = metal::length_squared(strain[0]) + metal::length_squared(strain[1]);
            return change < best.change ? Fit{steps, strain, change} : best;
        });
    };
    const auto joined = [&]() -> Repeating_lattice {
        const Fit best = fitted();
        return {cell + cell * best.strain, {{closes.x ? int2(best.steps[0]) : int2(0), closes.y ? int2(best.steps[1]) : int2(0)}}};
    };
    return metal::any(closes) ? joined() : Repeating_lattice{cell, {{int2(0), int2(0)}}};
}

#endif
