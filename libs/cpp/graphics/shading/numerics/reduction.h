#pragma once

#ifdef __METAL_VERSION__
#include "data/parameters/parameter.h"
#include "graphics/shading/primitives.h"

#include "iteration.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint group_threads = 1024U;
constexpr constant uint least_lanes = 16U;
constexpr constant uint group_waves = group_threads / least_lanes;

// --- [TYPES] ---------------------------------------------------------------------------

struct Worker {
    uint lane;
    uint lanes;

    static auto active() -> Worker { return {metal::simd_prefix_exclusive_sum(1U), metal::simd_sum(1U)}; }

    auto share(const uint count) const -> uint { return count / lanes + uint(lane < count % lanes); }
};

template <typename T>
struct Ranked {
    T before;
    T total;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RANKS]

template <typename T>
static inline auto simd_ranked(const T value) -> Ranked<T> {
    return {metal::simd_prefix_exclusive_sum(value), metal::simd_sum(value)};
}

static inline auto reserved(device metal::atomic_uint& used, const uint wanted) -> uint {
    const auto [before, total] = simd_ranked(wanted);
    const bool claims = metal::simd_is_first() && total > 0U;
    return metal::simd_broadcast_first(claims ? metal::atomic_fetch_add_explicit(&used, total, metal::memory_order_relaxed) : 0U) + before;
}

MEANING("Start of a range and its status. 0 grants it, 1 exceeds the limit and 2 exhausts the attempts") static inline auto reserve_range(
    device metal::atomic_uint& used, const ulong wanted, const uint maximum) -> uint2 {
    const uint first = metal::atomic_load_explicit(&used, metal::memory_order_relaxed);
    const auto claim = [&](const uint, const uint2 held) {
        uint seen = held.x;
        const auto advance = [&] {
            const bool taken = metal::atomic_compare_exchange_weak_explicit(&used, &seen, held.x + uint(wanted), metal::memory_order_relaxed, metal::memory_order_relaxed);
            return uint2(seen, taken ? 0U : 2U);
        };
        return held.x > maximum || wanted > maximum - held.x ? uint2(0U, 1U) : wanted > 0UL ? advance() : uint2(held.x, 0U);
    };
    return fold(Steps<~0U>(), uint2(first, 2U), claim, [](const uint2 held) { return held.y == 2U; });
}

static inline auto reserved(device metal::atomic_uint& used, const ulong wanted, const uint maximum) -> uint2 {
    const auto shared = [&] {
        const auto [before, total] = simd_ranked(uint2(uint(wanted) & 65535U, uint(wanted) >> 16U));
        const auto joined = [](const uint2 parts) { return ulong(parts.x) + (ulong(parts.y) << 16U); };
        const uint2 range = metal::simd_broadcast_first(metal::simd_is_first() ? reserve_range(used, joined(total), maximum) : uint2(0U));
        return range.y == 0U ? uint2(range.x + uint(joined(before)), 0U) : range;
    };
    return metal::simd_any(wanted > maximum) ? uint2(0U, 1U) : shared();
}

// --- [PARTITIONS]

template <uint Most, typename State, typename Step>
[[gnu::always_inline]] static inline auto fold_share(const uint count, const Worker worker, const State start, const Step step) -> State {
    return fold(Steps<Most>(worker.share(count)), start, [&](const uint turn, const State held) { return step(worker.lane + turn * worker.lanes, held); });
}

template <uint Most, typename Body>
[[gnu::always_inline]] static inline auto each_share(const uint count, const Worker worker, const Body body) -> uint {
    return fold_share<Most>(count, worker, 0U, [&](const uint index, const uint) { return (body(index), index + 1U); });
}

template <uint Capacity, typename Stored, typename Seen, typename Use>
[[gnu::always_inline]] static inline auto windowed(threadgroup Stored (&tile)[Capacity], const uint2 span, const uint2 position, const uint2 local, const uint2 size, const Seen seen, const Use use) {
    const auto shared = [&]() __attribute__((always_inline)) {
        const auto read = seen(position - local);
        each_share<Capacity>(span.x * span.y, {local.y * size.x + local.x, size.x * size.y}, [&](const uint index) { tile[index] = Stored(read(uint2(index % span.x, index / span.x))); });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        return use([&](const uint2 tap) { return decltype(read(tap))(tile[(local.y + tap.y) * span.x + local.x + tap.x]); });
    };
    return ulong(span.x) * span.y <= Capacity ? shared() : use(seen(position));
}

// --- [REDUCTIONS]

template <typename T, typename Reduce, typename Combine>
[[gnu::always_inline]] static inline auto group_reduced(
    const T value, const T identity, threadgroup T* const subtotals, threadgroup T& total, const Worker wave, const Reduce reduce, const Combine combine) -> T {
    const T subtotal = reduce(value);
    const auto across = [&] {
        static_cast<void>(metal::simd_is_first() ? (subtotals[wave.lane] = subtotal) : subtotal);
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        each(Steps<1U>(uint(wave.lane == 0U)), [&](const uint) {
            const T merged = reduce(fold_share<group_waves>(wave.lanes, Worker::active(), identity, [&](const uint at, const T held) { return combine(held, subtotals[at]); }));
            static_cast<void>(metal::simd_is_first() ? (total = merged) : merged);
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        return total;
    };
    return wave.lanes == 1U ? subtotal : across();
}

template <typename T>
static inline auto simd_total(const T value) -> T {
    return metal::simd_sum(value);
}

template <int Columns, int Rows>
static inline auto simd_total(const metal::matrix<float, Columns, Rows> value) -> metal::matrix<float, Columns, Rows> {
    return [&]<int... Column>(metal::integer_sequence<int, Column...>) { return metal::matrix<float, Columns, Rows>(metal::simd_sum(value[Column])...); }(metal::make_integer_sequence<int, Columns>{});
}

template <typename T>
[[gnu::always_inline]] static inline auto group_sum(const T value, threadgroup T* const subtotals, threadgroup T& total, const Worker wave) -> T {
    return group_reduced(value, T(0.0F), subtotals, total, wave, [](const T share) { return simd_total(share); }, [](const T held, const T share) { return held + share; });
}

template <uint Most, typename Read, typename Write>
[[gnu::always_inline]] static inline auto simd_scan(const uint count, const Read read, const Write write) {
    const Worker worker = Worker::active();
    const auto zero = decltype(read(0U))(0U);
    return fold(Steps<Most>(Worker{0U, worker.lanes}.share(count)), zero, [&](const uint turn, const auto prior) {
        const uint start = turn * worker.lanes;
        const uint index = start + worker.lane;
        const bool present = worker.lane < count - start;
        const auto own = present ? read(index) : zero;
        const auto through = prior + metal::simd_prefix_inclusive_sum(own);
        const auto total = prior + metal::simd_sum(own);
        return present ? (write(index, through, own), total) : total;
    });
}

// --- [WIDE_SUMS]

static inline auto add_wide(device uint (&words)[2], const long amount) -> uint {
    const auto added = [](device uint& word, const uint part) {
        return part != 0U ? metal::atomic_fetch_add_explicit(reinterpret_cast<device metal::atomic_uint*>(&word), part, metal::memory_order_relaxed) : 0U;
    };
    const uint low = uint(amount);
    const uint carried = uint(added(words[0], low) > UINT_MAX - low);
    return added(words[1], uint(amount >> 32) + carried);
}

static inline auto wide_sum(const device uint (&words)[2]) -> long { return as_type<long>(uint2(words[0], words[1])); }

// --- [HISTOGRAMS]

template <uint Bins, typename Observe>
[[gnu::always_inline]] static inline auto tallied(threadgroup metal::atomic_uint (&counts)[Bins], const uint count, const Worker worker, const Observe observe) {
    each_share<Bins>(count, worker, [&](const uint bin) { metal::atomic_store_explicit(&counts[bin], 0U, metal::memory_order_relaxed); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto observed = observe(&counts[0]);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    return observed;
}

template <uint Bins, typename Observe>
[[gnu::always_inline]] static inline auto add_tallies(
    device metal::atomic_uint* const totals, threadgroup metal::atomic_uint (&counts)[Bins], const uint count, const Worker worker, const Observe observe) {
    const auto observed = tallied(counts, count, worker, observe);
    each_share<Bins>(count, worker, [&](const uint bin) {
        const uint tally = metal::atomic_load_explicit(&counts[bin], metal::memory_order_relaxed);
        return tally != 0U ? metal::atomic_fetch_add_explicit(&totals[bin], tally, metal::memory_order_relaxed) : 0U;
    });
    return observed;
}

template <typename Histogram>
[[gnu::always_inline]] static inline auto histogram_vote(const Histogram counts, const uint bin, const uint votes) -> uint {
    const bool uniform = metal::simd_all(bin == metal::simd_broadcast_first(bin));
    const uint tally = uniform ? metal::simd_sum(votes) : votes;
    return !uniform || metal::simd_is_first() ? metal::atomic_fetch_add_explicit(&counts[bin], tally, metal::memory_order_relaxed) : 0U;
}

template <uint Bins, typename Count, typename Observe>
[[gnu::always_inline]] static inline auto cumulative_histogram(
    threadgroup metal::atomic_uint (&counts)[Bins], threadgroup Count (&cumulative)[Bins], const Worker worker, const uint wave, const Observe observe) {
    const auto recorded = tallied(counts, Bins, worker, [&](const auto bins) { return observe([&](const uint bin, const uint votes) { return histogram_vote(bins, bin, votes); }); });
    each(Steps<1U>(uint(wave == 0U)), [&](const uint) {
        return simd_scan<Bins>(
            Bins,
            [&](const uint bin) { return metal::atomic_load_explicit(&counts[bin], metal::memory_order_relaxed); },
            [&](const uint bin, const uint through, const uint) { cumulative[bin] = as_type<Count>(through); });
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    return recorded;
}

static inline auto nearest_rank(const uint count, const float share) -> uint {
    constexpr uint fraction_bits = FLT_MANT_DIG - 1U;
    constexpr uint leading = 1U << fraction_bits;
    const uint bits = as_type<uint>(metal::saturate(share));
    const uint shift = metal::min(FLT_MAX_EXP - 1U + fraction_bits - (bits >> fraction_bits), uint(sizeof(ulong) * CHAR_BIT) - 1U);
    const ulong product = ulong(leading | (bits & (leading - 1U))) * ulong(count);
    return 1U + uint((metal::max(product, 1UL) - 1UL) >> shift);
}

template <typename Read>
static inline auto histogram_rank(const uint bins, const float share, const Read read) -> uint {
    const uint rank = nearest_rank(read(bins - 1U), share);
    return partition_point(0U, bins, [&](const uint at) { return read(at) < rank; });
}

#endif
