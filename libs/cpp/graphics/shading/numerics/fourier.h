#pragma once

#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "iteration.h"
#include "reduction.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

CONSTANT uint32_t shading_fourier_longest = 32768U / (2U * sizeof(packed_float4));
CONSTANT uint32_t shading_fourier_radix = 16U;

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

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

    template <typename Load>
    auto operator()(const Fourier_waves storage, const float sense, const Load load) const -> Fourier_waves;

private:
    static constexpr constant float2 sixteenths[] = {
        float2(1.0F, 0.0F),
        float2(0.92387953F, 0.38268343F),
        float2(M_SQRT1_2_F, M_SQRT1_2_F),
        float2(0.38268343F, 0.92387953F),
        float2(0.0F, 1.0F),
        float2(-0.38268343F, 0.92387953F),
        float2(-M_SQRT1_2_F, M_SQRT1_2_F),
        float2(-0.92387953F, 0.38268343F)
    };
    static constexpr constant float2 fifths[] = {
        float2(1.0F, 0.0F), float2(0.30901699F, 0.95105652F), float2(-0.80901699F, 0.58778525F), float2(-0.80901699F, -0.58778525F), float2(0.30901699F, -0.95105652F)
    };
    static constexpr constant float2 thirds[] = {float2(1.0F, 0.0F), float2(-0.5F, 0.8660254F), float2(-0.5F, -0.8660254F)};

    static constexpr constant uint most_stages = 6U;
    static_assert(3U * 3U * 3U * 3U * 3U * 3U < shading_fourier_longest && shading_fourier_longest < 3U * 3U * 3U * 3U * 3U * 3U * 2U);

    struct Turns {
        metal::array<float2, 4U> ones;
        metal::array<float2, 4U> fours;

        static auto of(const float2 step) -> Turns;
        auto operator()(const uint power) const -> float2;
    };

    template <uint Radix, typename Wave>
    static auto butterfly(const Wave wave) -> metal::array<float4, Radix>;

    template <uint Radix>
    auto stage(const uint span, const Fourier_waves waves) const -> void;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COMPLEX_NUMBERS]

static inline auto complex_product(const float2 factor, const float2 value) -> float2 { return factor.x * value + factor.y * float2(-value.y, value.x); }

static inline auto complex_product(const float2 factor, const float4 pair) -> float4 { return factor.x * pair + factor.y * float4(-pair.y, pair.x, -pair.w, pair.z); }

static inline auto complex_product(const float4 first, const float4 second) -> float4 { return float4(complex_product(first.xy, second.xy), complex_product(first.zw, second.zw)); }

static inline auto conjugate(const float2 value) -> float2 { return float2(value.x, -value.y); }

// --- [TRANSFORMS]

inline auto Fourier_line::Turns::of(const float2 step) -> Turns {
    const auto powers = [](const float2 base) {
        const float2 squared = complex_product(base, base);
        return metal::array<float2, 4U>{{float2(1.0F, 0.0F), base, squared, complex_product(squared, base)}};
    };
    const auto low = powers(step);
    return {low, powers(complex_product(low[2], low[2]))};
}

inline auto Fourier_line::Turns::operator()(const uint power) const -> float2 { return complex_product(ones[power % 4U], fours[power / 4U]); }

template <uint Radix, typename Wave>
[[gnu::always_inline]] inline auto Fourier_line::butterfly(const Wave wave) -> metal::array<float4, Radix> {
    return by_reference([&]() __attribute__((always_inline)) -> metal::array<float4, Radix> {
        if constexpr (Radix == 1U) {
            return {{wave(0U)}};
        } else if constexpr (Radix % 2U == 0U) {
            constexpr uint middle = Radix / 2U;
            const auto even = butterfly<middle>([&](const uint at) { return wave(2U * at); });
            const auto odd = butterfly<middle>([&](const uint at) { return wave(2U * at + 1U); });
            return collected<Radix>([&](const uint at) {
                const float4 turned = complex_product(conjugate(sixteenths[at % middle * (shading_fourier_radix / Radix)]), odd[at % middle]);
                return at < middle ? even[at % middle] + turned : even[at % middle] - turned;
            });
        } else {
            const constant float2* const roots = Radix == 3U ? thirds : fifths;
            return collected<Radix>([&](const uint order) {
                const auto paired = [&](const uint at) {
                    const float2 root = roots[at * order % Radix];
                    const float4 ahead = wave(at);
                    const float4 behind = wave(Radix - at);
                    return root.x * (ahead + behind) - complex_product(float2(0.0F, root.y), ahead - behind);
                };
                return unrolled<1, int(Radix / 2U) + 1>(wave(0U), [&](const int at, const float4 sum) { return sum + paired(uint(at)); });
            });
        }
    });
}

template <uint Radix>
inline auto Fourier_line::stage(const uint span, const Fourier_waves waves) const -> void {
    const uint stride = size / Radix;
    each_share<shading_fourier_longest / Radix>(stride, worker, [&](const uint at) {
        const uint within = at % span;
        const Turns turns = Turns::of(bearing(-math_tau * float(within) / float(span * Radix)));
        const auto turned = collected<Radix>([&](const uint tap) { return complex_product(turns(tap), waves.held[at + tap * stride]); });
        const auto joined = butterfly<Radix>([&](const uint tap) { return turned[tap]; });
        [&]<uint... Tap>(metal::integer_sequence<uint, Tap...>) { ((waves.spare[(at - within) * Radix + within + Tap * span] = joined[Tap]), ...); }(metal::make_integer_sequence<uint, Radix>{});
    });
}

template <typename Load>
inline auto Fourier_line::operator()(const Fourier_waves storage, const float sense, const Load load) const -> Fourier_waves {
    struct Progress {
        uint span;
        Fourier_waves waves;
    };

    const Fourier_waves loaded{storage.spare, storage.held, sense};
    each_share<shading_fourier_longest>(size, worker, [&](const uint at) { loaded.held[at] = load(at) * float2(1.0F, sense).xyxy; });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto advanced = [&](const uint, const Progress done) {
        const uint left = size / done.span;
        const uint radix = left % shading_fourier_radix == 0U ? shading_fourier_radix : left % 5U == 0U ? 5U : left % 3U == 0U ? 3U : left % 4U == 0U ? 4U : 2U;
        chosen<2U, 3U, 4U, 5U, shading_fourier_radix>(radix, [&](const auto known) { return stage<decltype(known)::value>(done.span, done.waves); });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        return Progress{done.span * radix, {done.waves.spare, done.waves.held, sense}};
    };
    return fold(Steps<most_stages>(), Progress{1U, loaded}, advanced, [&](const Progress done) { return done.span < size; }).waves;
}

#endif
