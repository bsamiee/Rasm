#pragma once

#include "data/parameters/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shading_random_seed {
    int32_t seed;
    uint32_t draw SEED("Number of the draw. Held for a clip it keeps every place, and another number draws them again");
    uint32_t stream MEANING("Use the draw serves, apart from every other use of one seed");
} shading_random_seed;

static_assert(sizeof(shading_random_seed) == 12U && alignof(shading_random_seed) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline uint32_t shading_mixed_word(const uint32_t word) {
    const uint32_t first = STATIC_CAST(uint32_t, STATIC_CAST(uint64_t, word ^ (word >> 16U)) * 0x21F0AAADU & 0xFFFFFFFFU);
    const uint32_t second = STATIC_CAST(uint32_t, STATIC_CAST(uint64_t, first ^ (first >> 15U)) * 0x735A2D97U & 0xFFFFFFFFU);
    return second ^ (second >> 15U);
}

#ifndef __METAL_VERSION__
#pragma clang assume_nonnull begin
#pragma clang unsafe_buffer_usage begin

static inline uint32_t shading_seed_taken(const uint32_t held, const uint32_t word, const uint32_t factor, const uint32_t turn, const uint32_t after) {
    const uint32_t sum = STATIC_CAST(uint32_t, held + STATIC_CAST(uint64_t, word) * factor & 0xFFFFFFFFU);
    return STATIC_CAST(uint32_t, STATIC_CAST(uint64_t, sum << turn | sum >> (32U - turn)) * after & 0xFFFFFFFFU);
}

static inline uint32_t shading_seed_mixed(const uint32_t held) {
    const uint32_t first = STATIC_CAST(uint32_t, STATIC_CAST(uint64_t, held ^ held >> 15U) * 2246822519U & 0xFFFFFFFFU);
    const uint32_t second = STATIC_CAST(uint32_t, STATIC_CAST(uint64_t, first ^ first >> 13U) * 3266489917U & 0xFFFFFFFFU);
    return second ^ second >> 16U;
}

static inline uint32_t shading_seed_word(const uint8_t* const bytes) {
    return STATIC_CAST(uint32_t, bytes[0]) | STATIC_CAST(uint32_t, bytes[1]) << 8U | STATIC_CAST(uint32_t, bytes[2]) << 16U | STATIC_CAST(uint32_t, bytes[3]) << 24U;
}

MEANING("Stream named by a key in UTF-8, by XXH32") static inline uint32_t shading_seed_stream(const char* const name) {
    const uint8_t* const bytes = STATIC_CAST(const uint8_t*, STATIC_CAST(const void*, name));
    const uint32_t count = STATIC_CAST(uint32_t, __builtin_strlen(name));
    const uint32_t turns[4] = {1U, 7U, 12U, 18U};
    uint32_t lanes[4] = {606290984U, 2246822519U, 0U, 1640531535U};
    uint32_t at = 0U;
    for (; at + 16U <= count; at += 16U) {
        for (uint32_t lane = 0U; lane < 4U; lane++) {
            lanes[lane] = shading_seed_taken(lanes[lane], shading_seed_word(bytes + at + sizeof(uint32_t) * lane), 2246822519U, 13U, 2654435761U);
        }
    }
    uint32_t held = count >= 16U ? 0U : 374761393U;
    for (uint32_t lane = 0U; count >= 16U && lane < 4U; lane++) {
        held = STATIC_CAST(uint32_t, STATIC_CAST(uint64_t, held) + (lanes[lane] << turns[lane] | lanes[lane] >> (32U - turns[lane])) & 0xFFFFFFFFU);
    }
    held = STATIC_CAST(uint32_t, STATIC_CAST(uint64_t, held) + count & 0xFFFFFFFFU);
    for (; at + 4U <= count; at += 4U) {
        held = shading_seed_taken(held, shading_seed_word(bytes + at), 3266489917U, 17U, 668265263U);
    }
    for (; at < count; at++) {
        held = shading_seed_taken(held, bytes[at], 374761393U, 11U, 2654435761U);
    }
    return shading_seed_mixed(held);
}

MEANING("Stream of one use of another, by its number") static inline uint32_t shading_seed_use(const uint32_t stream, const uint32_t use) {
    const uint32_t held = shading_seed_taken(374761393U + 8U, stream, 3266489917U, 17U, 668265263U);
    return shading_seed_mixed(shading_seed_taken(held, use, 3266489917U, 17U, 668265263U));
}

MEANING("One word of a whole seed, for a field that takes no more") static inline uint32_t shading_seed_hashed(const shading_random_seed seed) {
    const uint32_t numbered = shading_seed_taken(374761393U + 12U, STATIC_CAST(uint32_t, seed.seed), 3266489917U, 17U, 668265263U);
    const uint32_t drawn = shading_seed_taken(numbered, seed.draw, 3266489917U, 17U, 668265263U);
    return shading_seed_mixed(shading_seed_taken(drawn, seed.stream, 3266489917U, 17U, 668265263U));
}

#pragma clang unsafe_buffer_usage end
#pragma clang assume_nonnull end
#endif

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint golden_ratio = 0x9E3779B9U;
constexpr constant uint4 word_factors(1U, golden_ratio, 0x85EBCA77U, 0xC2B2AE3DU);

// --- [TYPES] ---------------------------------------------------------------------------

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

template <int Rank>
struct Lattice {
    static constexpr constant int rank = Rank;
    static constexpr constant int lanes = (Rank > 1 ? Rank : 2);
    metal::vec<int, lanes> cell;
    metal::vec<float, lanes> origin;
    metal::vec<float, lanes> local;
    metal::vec<int, lanes> period;
    int slant MEANING("Cells the first axis has moved over each time the second comes round") = 0;

    static auto at(const metal::vec<float, lanes> point, const metal::vec<int, lanes> cells = metal::vec<int, lanes>(0), const int aside = 0) -> Lattice;

    auto shifted(const metal::vec<float, lanes> travel) const -> Lattice;

    template <bool Tiled = false>
    auto neighbor(const metal::vec<int, lanes> offset) const -> metal::vec<int, lanes>;

    template <bool Tiled>
    auto row(const metal::vec<int, lanes> corner, const uint field) const -> uint4;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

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

template <int Lanes>
static inline auto pcg(const metal::vec<uint, Lanes> words) -> metal::vec<uint, Lanes> {
    const auto stirred = [](const metal::vec<uint, Lanes> held) {
        const uint x = held.x + held.y * held[Lanes - 1];
        const uint y = held.y + held.z * x;
        const uint z = held.z + x * y;
        const uint4 whole(x, y, z, held[Lanes - 1] + y * z);
        return lanes_of<Lanes, uint>([&](const int lane) { return whole[lane]; });
    };
    const metal::vec<uint, Lanes> mixed = stirred(words * 1664525U + 1013904223U);
    return stirred(mixed ^ (mixed >> 16U));
}

template <typename Words>
static inline auto nested_scramble(const Words reversed, const Words seed) -> Words {
    const Words spread = (reversed ^ (reversed * 0x3D20ADEAU)) + seed;
    const Words scaled = spread * ((seed >> 16U) | 1U);
    const Words folded = scaled ^ (scaled * 0x05526C56U);
    return folded ^ (folded * 0x53A22864U);
}

static inline auto seeded(const shading_random_seed seed) -> uint { return pcg(uint3(as_type<uint>(seed.seed), seed.draw, seed.stream)).x; }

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
static inline auto shading_mixed_word(const metal::vec<uint, Lanes> words) -> metal::vec<uint, Lanes> {
    return lanes_of<Lanes, uint>([&](const int lane) { return shading_mixed_word(words[lane]); });
}

template <int Axis = 0, int L>
static inline auto mixed_cell(const uint held, const metal::vec<uint, L> cell) -> uint {
    if constexpr (Axis < L) {
        return mixed_cell<Axis + 1>(shading_mixed_word(held + cell[Axis]), cell);
    } else {
        return held;
    }
}

static inline auto cell_root(const uint field) -> uint { return field * golden_ratio + 0x6A09E667U; }

static inline auto cell_words(const uint mixed) -> uint4 {
    const uint4 lanes = mixed * word_factors;
    return lanes ^ (lanes >> 16U);
}

static inline auto cell_word(const uint4 mixed, const int word) -> uint4 {
    const uint4 lanes = mixed * word_factors[word];
    return lanes ^ (lanes >> 16U);
}

template <int L>
static inline auto hashed(const metal::vec<int, L> cell, const uint field) -> uint4 {
    return cell_words(mixed_cell(cell_root(field), as_type<metal::vec<uint, L>>(cell)));
}

// --- [LATTICES]

template <int L>
static inline auto whole_turns(const metal::vec<int, L> cell, const metal::vec<int, L> period) -> metal::vec<int, L> {
    const metal::vec<int, L> size = metal::max(period, 1);
    const auto near = metal::vec<int, L>(metal::floor(metal::vec<float, L>(cell) / metal::vec<float, L>(size)));
    const metal::vec<int, L> left = cell - near * size;
    return metal::select(metal::vec<int, L>(0), near + metal::vec<int, L>(left >= size) - metal::vec<int, L>(left < 0), period > 0);
}

template <bool Tiled, int L>
static inline auto wrapped_cell(const metal::vec<int, L> cell, const metal::vec<int, L> period, const int slant = 0) -> metal::vec<int, L> {
    if constexpr (Tiled) {
        const int moved = slant * whole_turns(cell, period)[1];
        const metal::vec<int, L> straight = cell - lanes_of<L, int>([&](const int axis) { return axis == 0 ? moved : 0; });
        return straight - whole_turns(straight, period) * period;
    } else {
        return cell;
    }
}

template <int Rank>
inline auto Lattice<Rank>::at(const metal::vec<float, lanes> point, const metal::vec<int, lanes> cells, const int aside) -> Lattice {
#pragma METAL fp math_mode(safe)
    const auto finite = lanes_of<lanes, float>([&](const int axis) { return axis < Rank && metal::isfinite(point[axis]) ? point[axis] : 0.0F; });
    const metal::vec<float, lanes> whole = metal::floor(finite);
    const auto hash = [&] {
        return lanes_of<lanes, int>([&](const int axis) {
            const float prior = cells[axis] > 0 ? coordinate_remainder(whole[axis], float(cells[axis])) : whole[axis];
            return as_type<int>(wrap_hash_cell<uint>(prior));
        });
    };
    return {metal::all(metal::abs(whole) < 0x1p31F) ? metal::vec<int, lanes>(whole) : hash(), whole, finite - whole, cells, aside};
}

template <int Rank>
inline auto Lattice<Rank>::shifted(const metal::vec<float, lanes> travel) const -> Lattice {
#pragma METAL fp math_mode(safe)
    const Lattice step = at(travel);
    const metal::vec<float, lanes> sum = local + step.local;
    const metal::vec<float, lanes> carry = metal::floor(sum);
    return {neighbor(step.neighbor(metal::vec<int, lanes>(carry))), origin + step.origin + carry, sum - carry, period, slant};
}

template <int Rank>
template <bool Tiled>
inline auto Lattice<Rank>::neighbor(const metal::vec<int, lanes> offset) const -> metal::vec<int, lanes> {
    const metal::vec<int, lanes> near = as_type<metal::vec<int, lanes>>(as_type<metal::vec<uint, lanes>>(cell) + as_type<metal::vec<uint, lanes>>(offset));
    return wrapped_cell<Tiled>(near, period, slant);
}

template <int Rank>
template <bool Tiled>
inline auto Lattice<Rank>::row(const metal::vec<int, lanes> corner, const uint field) const -> uint4 {
    constexpr int last = Rank - 1;
    const auto base = neighbor(corner);
    const auto first = as_type<metal::vec<uint, lanes>>(wrapped_cell<Tiled>(base, period, slant));
    const int4 along = as_type<int4>(as_type<uint>(base[last]) + uint4(0U, 1U, 2U, 3U));
    const auto wrapped = [&](const int4 cells, const int axis) {
        const int4 size(period[axis]);
        return as_type<uint4>(Tiled ? cells - whole_turns(cells, size) * size : cells);
    };
    const auto prefix = [&] {
        if constexpr (Tiled && Rank == 2) {
            return shading_mixed_word(cell_root(field) + wrapped(int4(base[0]) - slant * whole_turns(along, int4(period[1])), 0));
        } else {
            return unrolled<0, last>(cell_root(field), [&](const int axis, const uint held) { return shading_mixed_word(held + first[axis]); });
        }
    };
    return unrolled<Rank, lanes>(shading_mixed_word(prefix() + wrapped(along, last)), [&](const int axis, const uint4 held) { return shading_mixed_word(held + first[axis]); });
}

template <int L>
static inline auto lattice_at(const metal::vec<float, L> point) -> Lattice<L> {
    return Lattice<L>::at(point);
}

static inline auto lattice_at(const float point) -> Lattice<1> { return Lattice<1>::at(float2(point, 0.0F)); }

template <int Rank>
static inline auto lattice_at(const Lattice<Rank> lattice) -> Lattice<Rank> {
    return lattice;
}

template <typename Point>
static inline auto lattice_at(const Point point, const float rate) {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const Point product = point * rate;
    return lattice_at(product).shifted(metal::fma(point, Point(rate), -product));
}

template <int Rank, int Spread = Rank, typename T, typename Step>
[[gnu::always_inline]] static inline auto neighborhood(const T& initial, const Step& step) {
    constexpr metal::array<uint, 5> stride{{1U, 3U, 9U, 27U, 81U}};
    return fold(Steps<stride[Spread]>(), initial, [&](const uint index, const T& held) __attribute__((always_inline)) {
        return step(held, lanes_of<Lattice<Rank>::lanes, int>([&](const int axis) { return axis < Spread ? int(index / stride[uint(axis)] % 3U) - 1 : 0; }));
    });
}

// --- [DISTRIBUTIONS]

static inline auto trapezoid_cdf(const float level, const float2 widths) -> float {
    const float end = widths.x + widths.y;
    const float wide = metal::max(widths.x, widths.y);
    const float narrow = metal::min(widths.x, widths.y);
    const float tail = metal::max(metal::min(level, end - level), 0.0F);
    const float fraction = wide <= 0.0F ? 0.0F : tail < narrow ? (0.5F * tail / wide) * (tail / narrow) : (tail - 0.5F * narrow) / wide;
    return level < 0.5F * end ? fraction : 1.0F - fraction;
}

// --- [DRAWS]

template <uint Count, typename Weight>
static inline auto weighted_index(const Steps<Count> choices, const float rank, const float total, const Weight& weight) -> uint {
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

template <typename... Key>
static inline auto unit_draws(const uint key, const Key... more) -> float4 {
    static_assert(sizeof...(Key) < 4U, "A draw has at most four keys");
    const metal::array<uint, 4> words{{key, uint(more)...}};
    return unit_draws(pcg(uint4(words[0], words[1], words[2], words[3])));
}

static inline auto signed_draws(const uint4 words) -> float4 { return 2.0F * unit_draws(words) - 1.0F; }

template <int L>
static inline auto unit_draws(const metal::vec<int, L> cell, const uint field) -> float4 {
    return unit_draws(hashed(cell, field));
}

template <int L>
static inline auto normal_draws(const metal::vec<int, L> cell, const uint field) -> float4 {
    return normal_quantile(unit_draws(cell, field));
}
#endif
