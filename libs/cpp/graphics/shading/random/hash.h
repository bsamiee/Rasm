#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct metal_seed_parameters {
    int32_t seed;
    uint32_t draw MEANING("Number of the draw. Held for a clip it keeps every place, and another number draws them again");
    uint32_t stream MEANING("Use the draw serves, apart from every other use of one seed");
} metal_seed_parameters;

static_assert(sizeof(metal_seed_parameters) == 12U && alignof(metal_seed_parameters) == 4U);

#ifdef __METAL_VERSION__

template <int L>
struct Cell_window {
    metal::vec<int, L> low;
    metal::vec<uint, L> extent;

    static auto between(const metal::vec<int, L> first, const metal::vec<int, L> last, const uint widest) -> Cell_window {
        return {first, metal::vec<uint, L>(metal::clamp(last - first + 1, 0, int(widest)))};
    }

    auto count() const -> uint {
        return unrolled<0, L>(1U, [&](const int axis, const uint held) { return held * extent[axis]; });
    }

    auto operator[](const uint index) const -> metal::vec<int, L>;
};

#endif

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

// --- [CELLS]

template <int L>
static inline auto cell_at(const uint index, const metal::vec<uint, L> extent) -> metal::vec<int, L> {
    struct Walk {
        metal::vec<uint, L> place;
        uint left;
    };

    const Walk ended = unrolled<0, L - 1>(Walk{metal::vec<uint, L>(0U), index}, [&](const int axis, const Walk held) {
        const uint whole = held.left / extent[axis];
        const uint own = held.left - whole * extent[axis];
        return Walk{lanes_of<L, uint>([&](const int lane) { return lane == axis ? own : held.place[lane]; }), whole};
    });
    return metal::vec<int, L>(lanes_of<L, uint>([&](const int lane) { return lane == L - 1 ? ended.left : ended.place[lane]; }));
}

template <int L>
inline auto Cell_window<L>::operator[](const uint index) const -> metal::vec<int, L> {
    return low + cell_at(index, extent);
}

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
