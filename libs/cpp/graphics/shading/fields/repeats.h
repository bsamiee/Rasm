#pragma once

#include "graphics/shading/parameter.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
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
    metal::float2x2 inverse;
    metal::array<int2, 2> steps;

    auto wrapped(const int2 site, const int halvings = 0) const -> int2 {
        const auto crossed = [](const int2 a, const int2 b) { return long(a.x) * long(b.y) - long(a.y) * long(b.x); };
        const int2 across = steps[0] * (1 << halvings);
        const int2 down = steps[1] * (1 << halvings);
        const int2 first = metal::any(across != 0) ? across : int2(down.y, -down.x);
        const int2 second = metal::any(down != 0) ? down : int2(-across.y, across.x);
        const long area = crossed(first, second);
        const auto turns = [&](const long share) {
            const long whole = share / area;
            const bool past = share != whole * area && (share < 0) != (area < 0);
            return int(whole) - int(past);
        };
        return area != 0 ? site - across * turns(crossed(site, second)) - down * turns(crossed(first, site)) : site;
    }
};

static inline auto repeating(const metal::float2x2 cell, const float2 period) -> Repeating_lattice {
    struct Fit {
        metal::float2x2 change;
        metal::float2x2 steps;
        float size;
    };

    const auto inverted = [](const metal::float2x2 held) { return metal::float2x2(float2(held[1].y, -held[0].y), float2(-held[1].x, held[0].x)) * (1.0F / metal::determinant(held)); };
    const metal::float2x2 places = inverted(cell);
    const metal::float2x2 wanted(places[0] * period.x, places[1] * period.y);
    const auto whole = [&](const int axis, const uint corner) {
        const float2 low = metal::floor(wanted[axis]);
        return low + metal::select(float2(0.0F), float2((uint2(corner) >> uint2(0U, 1U)) & 1U), wanted[axis] > low);
    };
    const auto nearest = [](const Fit best, const Fit next) { return next.size < best.size ? next : best; };
    const Fit none{metal::float2x2(0.0F), metal::float2x2(0.0F), INFINITY};
    const auto joined = [&](const metal::float2x2 fitted, const metal::float2x2 steps) -> Repeating_lattice { return {fitted, inverted(fitted), {{int2(steps[0]), int2(steps[1])}}}; };
    const auto both = [&] {
        const Fit found = fold(Steps<16U>(), none, [&](const uint index, const Fit best) {
            const metal::float2x2 steps(whole(0, index), whole(1, index >> 2U));
            const metal::float2x2 change = (wanted - steps) * inverted(steps);
            return nearest(best, Fit{change, steps, metal::length_squared(change[0]) + metal::length_squared(change[1])});
        });
        return joined(cell + cell * found.change, found.steps);
    };
    const auto single = [&](const int axis) {
        const float2 target = axis == 0 ? float2(period.x, 0.0F) : float2(0.0F, period.y);
        const Fit found = fold(Steps<4U>(), none, [&](const uint index, const Fit best) {
            const float2 taken = whole(axis, index);
            const float2 reached = cell * taken;
            const float2 turn = float2(metal::dot(reached, target), wedge(reached, target)) / metal::length_squared(reached);
            const metal::float2x2 steps(axis == 0 ? taken : float2(0.0F), axis == 0 ? float2(0.0F) : taken);
            return nearest(best, Fit{rotation(turn), steps, metal::length_squared(turn - float2(1.0F, 0.0F))});
        });
        return joined(found.change * cell, found.steps);
    };
    return metal::all(period > 0.0F) ? both() : period.x > 0.0F ? single(0) : period.y > 0.0F ? single(1) : Repeating_lattice{cell, places, {{int2(0), int2(0)}}};
}

#endif
