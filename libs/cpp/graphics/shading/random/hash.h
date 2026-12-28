#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct metal_seed_parameters {
    int32_t seed;
    uint32_t draw MEANING("Number of the draw. Held for a clip it keeps every place, and another number draws them again");
    uint32_t stream MEANING("Use the draw serves, apart from every other use of one seed");
} metal_seed_parameters;

static_assert(sizeof(metal_seed_parameters) == 12U && alignof(metal_seed_parameters) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wold-style-cast"

static inline uint32_t mixed_word(const uint32_t word) {
    const uint32_t first = (uint32_t)((uint64_t)(word ^ (word >> 16U)) * 0x21F0AAADU & 0xFFFFFFFFU);
    const uint32_t second = (uint32_t)((uint64_t)(first ^ (first >> 15U)) * 0x735A2D97U & 0xFFFFFFFFU);
    return second ^ (second >> 15U);
}

#pragma clang diagnostic pop

#ifdef __METAL_VERSION__

// --- [PCG]

static inline auto pcg_round(const uint4 words) -> uint4 {
    const uint x = words.x + words.y * words.w;
    const uint y = words.y + words.z * x;
    const uint z = words.z + x * y;
    return uint4(x, y, z, words.w + y * z);
}

static inline auto pcg_round(const uint3 words) -> uint3 { return pcg_round(words.xyzz).xyz; }

template <int Lanes>
static inline auto pcg(const metal::vec<uint, Lanes> words) -> metal::vec<uint, Lanes> {
    const metal::vec<uint, Lanes> mixed = pcg_round(words * 1664525U + 1013904223U);
    return pcg_round(mixed ^ (mixed >> 16U));
}

template <typename Words>
static inline auto nested_scramble(const Words reversed, const Words seed) -> Words {
    const Words spread = (reversed ^ (reversed * 0x3D20ADEAU)) + seed;
    const Words scaled = spread * ((seed >> 16U) | 1U);
    const Words folded = scaled ^ (scaled * 0x05526C56U);
    return folded ^ (folded * 0x53A22864U);
}

static inline auto seeded(const metal_seed_parameters seed) -> uint { return pcg(uint3(as_type<uint>(seed.seed), seed.draw, seed.stream)).x; }

static inline auto branch(const uint field, const uint index) -> uint { return pcg(uint3(field, index, 0U)).x; }

template <typename Words, typename Coordinate>
static inline auto wrap_hash_cell(const Coordinate whole) -> Words {
#pragma METAL fp math_mode(safe)
    constexpr float period = 0x1p32F;
    const Coordinate finite = metal::select(Coordinate(0.0F), whole, metal::isfinite(whole));
    const Words residue = Words(metal::fract(metal::abs(finite) / period) * period);
    return metal::select(residue, Words(0U) - residue, finite < 0.0F);
}

template <int Lanes>
static inline auto mixed_word(const metal::vec<uint, Lanes> words) -> metal::vec<uint, Lanes> {
    return lanes_of<Lanes, uint>([&](const int lane) { return mixed_word(words[lane]); });
}

template <int Axis = 0, int L>
[[gnu::always_inline]] static inline auto mixed_cell(const uint held, const metal::vec<uint, L> cell) -> uint {
    if constexpr (Axis < L) {
        return mixed_cell<Axis + 1>(mixed_word(held + cell[Axis]), cell);
    } else {
        return held;
    }
}

constexpr constant uint golden_ratio = 0x9E3779B9U;

static inline auto cell_root(const uint field) -> uint { return field * golden_ratio + 0x6A09E667U; }

constexpr constant uint4 word_factors(1U, golden_ratio, 0x85EBCA77U, 0xC2B2AE3DU);

static inline auto cell_words(const uint mixed) -> uint4 {
    const uint4 lanes = mixed * word_factors;
    return lanes ^ (lanes >> 16U);
}

static inline auto cell_word(const uint4 mixed, const int word) -> uint4 {
    const uint4 lanes = mixed * word_factors[word];
    return lanes ^ (lanes >> 16U);
}

template <int L>
[[gnu::always_inline]] static inline auto hashed(const metal::vec<int, L> cell, const uint field) -> uint4 {
    return cell_words(mixed_cell(cell_root(field), as_type<metal::vec<uint, L>>(cell)));
}

// --- [DISTRIBUTIONS]

static inline auto uniform_cdf(const float level, const float2 widths) -> float {
    const float end = widths.x + widths.y;
    const float wide = metal::max(widths.x, widths.y);
    const float narrow = metal::min(widths.x, widths.y);
    const float tail = metal::max(metal::min(level, end - level), 0.0F);
    const float fraction = wide <= 0.0F ? 0.0F : tail < narrow ? (0.5F * tail / wide) * (tail / narrow) : (tail - 0.5F * narrow) / wide;
    return level < 0.5F * end ? fraction : 1.0F - fraction;
}

template <typename T>
static inline auto normal_survival(const T standard) -> T {
    constexpr float coefficient = 0.147F;
    const T squared = 0.5F * standard * standard;
    const T exponent = squared * (1.0F + (4.0F * M_1_PI_F - 1.0F) / (1.0F + coefficient * squared));
    const T window = metal::fast::exp(-exponent);
    const T root = metal::select(metal::sqrt(1.0F - window), metal::sqrt(exponent) * (1.0F - 0.25F * exponent), exponent < metal::sqrt(FLT_EPSILON));
    const T tail = 0.5F * window / (1.0F + root);
    return metal::select(tail, 1.0F - tail, standard < 0.0F);
}

// --- [QUANTILES]

constexpr constant metal::array<float2, 9> erfinv_coefficients{
    {{2.81022636e-08F, -0.000200214257F},
        {3.43273939e-07F, 0.000100950558F},
        {-3.5233877e-06F, 0.00134934322F},
        {-4.39150654e-06F, -0.00367342844F},
        {0.00021858087F, 0.00573950773F},
        {-0.00125372503F, -0.0076224613F},
        {-0.00417768164F, 0.00943887047F},
        {0.246640727F, 1.00167406F},
        {1.50140941F, 2.83297682F}}
};

template <typename T>
[[gnu::always_inline]] static inline auto erfinv(const T x, const T w) -> T {
#pragma METAL fp math_mode(safe)
    const auto central = w < 5.0F;
    const T argument = metal::select(metal::fast::sqrt(metal::select(w, T(0.0F), w == INFINITY)) - 3.0F, w - 2.5F, central);
    const auto coefficient = [&](const float2 row) { return metal::select(T(row.y), T(row.x), central); };
    const T value = fold(Steps<uint(erfinv_coefficients.size()) - 1U>(), coefficient(erfinv_coefficients[0]), [&](const uint term, const T total) {
        return metal::fma(total, argument, coefficient(erfinv_coefficients[term + 1U]));
    });
    return x * metal::select(value, w, w == INFINITY);
}

[[gnu::always_inline]] static inline auto erfinv(const float x) -> float {
#pragma METAL fp math_mode(safe)
    return erfinv(x, -metal::precise::log(metal::fma(-x, x, 1.0F)));
}

template <typename T>
[[gnu::always_inline]] static inline auto normal_quantile_from_tail(const T tail) -> T {
#pragma METAL fp math_mode(safe)
    const T twice = 2.0F * metal::abs(tail);
    return M_SQRT2_F * metal::copysign(erfinv(1.0F - twice, -metal::precise::log(twice * (2.0F - twice))), tail);
}

template <typename T>
[[gnu::always_inline]] static inline auto normal_quantile(const T p) -> T {
#pragma METAL fp math_mode(safe)
    const T tail = metal::select(1.0F - p, -p, p <= 0.5F);
    return normal_quantile_from_tail(metal::select(T(NAN), tail, p >= 0.0F && p <= 1.0F));
}

template <typename T>
static inline auto triangular_quantile(const T p) -> T {
    const T centered = 2.0F * p - 1.0F;
    return metal::copysign(1.0F - metal::sqrt(metal::max(1.0F - metal::abs(centered), 0.0F)), centered);
}

// --- [DRAWS]

template <uint Count, typename Weight>
static inline auto weighted_index(const Steps<Count> choices, const float rank, const float total, const Weight weight) -> uint {
    struct Cumulative_weight {
        float total_weight;
        uint index;
    };

    const float target = metal::min(rank, 1.0F - FLT_EPSILON) * total;
    return fold(
        choices,
        Cumulative_weight{},
        [&](const uint index, const Cumulative_weight held) {
            const float share = weight(index);
            return Cumulative_weight{held.total_weight + share, share > 0.0F ? index : held.index};
        },
        [&](const Cumulative_weight held) { return held.total_weight <= target; })
        .index;
}

template <int Lanes>
static inline auto unit_draws(const metal::vec<uint, Lanes> words) -> metal::vec<float, Lanes> {
    return metal::fma(metal::vec<float, Lanes>(words >> 9U), 0x1p-23F, 0x1p-24F);
}

static inline auto signed_draws(const uint4 words) -> float4 { return 2.0F * unit_draws(words) - 1.0F; }

template <int L>
static inline auto unit_draws(const metal::vec<int, L> cell, const uint field) -> float4 {
    return unit_draws(hashed(cell, field));
}

template <int L>
[[gnu::always_inline]] static inline auto normal_draws(const metal::vec<int, L> cell, const uint field) -> float4 {
    return normal_quantile(unit_draws(cell, field));
}
#endif
