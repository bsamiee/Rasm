#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/primitives.h"
#include "iteration.h"
#include "reduction.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint fourier_longest_line = 32768U / (2U * sizeof(float4));
constexpr constant uint fourier_most_stages = 6U;
static_assert(3U * 3U * 3U * 3U * 3U * 3U < fourier_longest_line && fourier_longest_line < 3U * 3U * 3U * 3U * 3U * 3U * 2U);
constexpr constant float2 fourier_sixteenths[] = {
    float2(1.0F, 0.0F),
    float2(0.92387953F, 0.38268343F),
    float2(M_SQRT1_2_F, M_SQRT1_2_F),
    float2(0.38268343F, 0.92387953F),
    float2(0.0F, 1.0F),
    float2(-0.38268343F, 0.92387953F),
    float2(-M_SQRT1_2_F, M_SQRT1_2_F),
    float2(-0.92387953F, 0.38268343F)
};
constexpr constant float2 fourier_fifths[] = {
    float2(1.0F, 0.0F), float2(0.30901699F, 0.95105652F), float2(-0.80901699F, 0.58778525F), float2(-0.80901699F, -0.58778525F), float2(0.30901699F, -0.95105652F)
};
constexpr constant float2 fourier_thirds[] = {float2(1.0F, 0.0F), float2(-0.5F, 0.8660254F), float2(-0.5F, -0.8660254F)};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COMPLEX]

static inline auto complex_product(const float2 factor, const float2 value) -> float2 { return factor.x * value + factor.y * float2(-value.y, value.x); }

static inline auto complex_product(const float2 factor, const float4 pair) -> float4 { return factor.x * pair + factor.y * float4(-pair.y, pair.x, -pair.w, pair.z); }

static inline auto complex_product(const float4 first, const float4 second) -> float4 { return float4(complex_product(first.xy, second.xy), complex_product(first.zw, second.zw)); }

static inline auto conjugate(const float2 value) -> float2 { return float2(value.x, -value.y); }

// --- [BUTTERFLIES]

template <uint Radix, typename Wave, uint... Pair>
static inline auto odd_butterfly(const Wave wave, const constant float2* const roots, metal::integer_sequence<uint, Pair...>) -> metal::array<float4, Radix> {
    const auto combined = [&](const uint order) {
        const auto pair = [&](const uint at) {
            const float2 root = roots[(at + 1U) * order % Radix];
            const float4 ahead = wave(at + 1U);
            const float4 behind = wave(Radix - 1U - at);
            return root.x * (ahead + behind) - complex_product(float2(0.0F, root.y), ahead - behind);
        };
        return (wave(0U) + ... + pair(Pair));
    };
    return collected(combined, metal::make_integer_sequence<uint, Radix>{});
}

template <typename Wave>
static inline auto butterfly(const Wave wave, metal::integral_constant<uint, 1U>) -> metal::array<float4, 1U> {
    return {{wave(0U)}};
}

template <typename Wave>
static inline auto butterfly(const Wave wave, metal::integral_constant<uint, 3U>) -> metal::array<float4, 3U> {
    return odd_butterfly<3U>(wave, fourier_thirds, metal::make_integer_sequence<uint, 1U>{});
}

template <typename Wave>
static inline auto butterfly(const Wave wave, metal::integral_constant<uint, 5U>) -> metal::array<float4, 5U> {
    return odd_butterfly<5U>(wave, fourier_fifths, metal::make_integer_sequence<uint, 2U>{});
}

template <typename Wave, uint Count>
static inline auto butterfly(const Wave wave, metal::integral_constant<uint, Count>) -> metal::array<float4, Count> {
    constexpr uint middle = Count / 2U;
    const auto even = butterfly([&](const uint at) { return wave(2U * at); }, metal::integral_constant<uint, middle>{});
    const auto odd = butterfly([&](const uint at) { return wave(2U * at + 1U); }, metal::integral_constant<uint, middle>{});
    const auto joined = [&](const uint at) {
        const float4 turned = complex_product(conjugate(fourier_sixteenths[at % middle * (16U / Count)]), odd[at % middle]);
        return at < middle ? even[at % middle] + turned : even[at % middle] - turned;
    };
    return collected(joined, metal::make_integer_sequence<uint, Count>{});
}

// --- [LINES]

static constexpr auto fourier_radix(const uint remaining) -> uint { return remaining % 16U == 0U ? 16U : remaining % 5U == 0U ? 5U : remaining % 3U == 0U ? 3U : remaining % 4U == 0U ? 4U : 2U; }

struct Fourier_turns {
    metal::array<float2, 4U> ones;
    metal::array<float2, 4U> fours;

    static auto of(const float2 step) -> Fourier_turns {
        const auto powers = [](const float2 base) {
            const float2 squared = complex_product(base, base);
            return metal::array<float2, 4U>{{float2(1.0F, 0.0F), base, squared, complex_product(squared, base)}};
        };
        const auto low = powers(step);
        return {low, powers(complex_product(low[2], low[2]))};
    }

    auto operator()(const uint power) const -> float2 { return complex_product(ones[power % 4U], fours[power / 4U]); }
};

struct Fourier_waves {
    threadgroup float4* held;
    threadgroup float4* spare;
    float sense;

    auto operator()(const uint at) const -> float4 { return held[at] * float2(1.0F, sense).xyxy; }
};

struct Fourier_line {
    uint size;
    Worker worker;

    static auto storage(threadgroup float4* const scratch, const uint size, const uint line) -> Fourier_waves { return {scratch + 2U * size * line, scratch + (2U * line + 1U) * size, 1.0F}; }

    template <uint Radix, uint... Tap>
    auto stage(const uint span, const Fourier_waves waves, metal::integer_sequence<uint, Tap...>) const -> void {
        const uint stride = size / Radix;
        each_share<fourier_longest_line / Radix>(stride, worker, [&](const uint at) {
            const uint within = at % span;
            const Fourier_turns turns = Fourier_turns::of(bearing(-math_tau * float(within) / float(span * Radix)));
            const metal::array<float4, Radix> turned{{complex_product(turns(Tap), waves.held[at + Tap * stride])...}};
            const auto joined = butterfly([&](const uint tap) { return turned[tap]; }, metal::integral_constant<uint, Radix>{});
            ((waves.spare[(at - within) * Radix + within + Tap * span] = joined[Tap]), ...);
        });
    }

    template <uint... Radix>
    auto stage(const uint radix, const uint span, const Fourier_waves waves, metal::integer_sequence<uint, Radix...>) const -> void {
        (static_cast<void>(radix == Radix ? (stage<Radix>(span, waves, metal::make_integer_sequence<uint, Radix>{}), 0U) : 0U), ...);
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    }

    template <typename Load>
    auto operator()(const Fourier_waves storage, const float sense, const Load load) const -> Fourier_waves {
        struct Progress {
            uint span;
            Fourier_waves waves;
        };

        const Fourier_waves loaded{storage.spare, storage.held, sense};
        each_share<fourier_longest_line>(size, worker, [&](const uint at) { loaded.held[at] = load(at) * float2(1.0F, sense).xyxy; });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        return fold(
            Steps<fourier_most_stages>(),
            Progress{1U, loaded},
            [&](const uint, const Progress done) {
                const uint radix = fourier_radix(size / done.span);
                stage(radix, done.span, done.waves, metal::integer_sequence<uint, 2U, 3U, 4U, 5U, 16U>{});
                return Progress{done.span * radix, {done.waves.spare, done.waves.held, sense}};
            },
            [&](const Progress done) { return done.span < size; })
            .waves;
    }
};
#endif
