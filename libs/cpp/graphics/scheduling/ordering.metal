#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "ordering.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint group_threads_most_waves = scheduling_group_threads / least_lanes;
constexpr constant uint sort_turns = scheduling_sort_block / scheduling_group_threads;
constexpr constant uint sort_most_blocks = 1U << 20U;

static_assert(scheduling_sum_block == scheduling_group_threads * sizeof(uint4) / sizeof(uint) && scheduling_sort_digits == scheduling_group_threads);

// --- [TYPES] ---------------------------------------------------------------------------

struct Block_entries {
    uint place;
    uint first;
    uint4 own;

    static auto of(const device uint* const values, const uint count, const uint place) -> Block_entries {
        const uint first = place * uint(sizeof(uint4) / sizeof(uint));
        const auto at = [&](const uint lane) { return first + lane < count ? values[first + lane] : 0U; };
        return {place, first, uint4(at(0U), at(1U), at(2U), at(3U))};
    }

    auto sum() const -> uint { return (own.x + own.y) + (own.z + own.w); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto group_at(const uint local) -> uint { return grid_group(uint2(local, 0U), uint2(scheduling_group_threads, 1U)).x; }

static inline auto blocks_of(const uint count, const uint size) -> uint { return count / size + 1U; }

static inline auto active_lanes(const bool participates) -> metal::simd_vote::vote_t { return static_cast<metal::simd_vote::vote_t>(metal::simd_ballot(participates)); }

static inline auto matching_lanes(const uint digit, const bool valid, const uint lanes) -> metal::simd_vote::vote_t {
    const auto participating = metal::extract_bits(active_lanes(valid), 0U, lanes);
    return fold(Steps<scheduling_sort_digit_bits>(), participating, [&](const uint bit, const metal::simd_vote::vote_t alike) {
        const bool raised = ((digit >> bit) & 1U) != 0U;
        const auto votes = active_lanes(raised);
        return alike & (raised ? votes : ~votes);
    });
}

static inline auto sort_digit(const scheduling_sort_round round, const uint key) -> uint { return (round.descending != 0U ? ~key : key) >> round.shift & round.mask; }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void scheduling_groups(device metal::packed_uint3& groups [[buffer(0)]], constant uint& count [[buffer(1)]], constant uint& size [[buffer(2)]]) {
    groups = metal::packed_uint3(blocks_of(count, size), 1U, 1U);
}

// --- [LISTS]

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void scheduling_list_starts(
    device scheduling_list_rank* const starts [[buffer(0)]], const device uint* const links [[buffer(1)]], constant uint& count [[buffer(2)]]) {
    const uint element = grid_index().x;
    element < count ? void(starts[element] = scheduling_list_rank::from(element, links[element])) : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void scheduling_list_ranks(device scheduling_list_rank* const ranks [[buffer(0)]],
    const device scheduling_list_rank* const held [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    constant uint& ways [[buffer(3)]],
    constant uint& reach [[buffer(4)]]) {
    const uint element = grid_index().x;
    const auto extended = [&](const uint index, const scheduling_list_rank walk) {
        const scheduling_list_rank beyond = held[walk.link];
        const bool nearer = beyond.link == ~0U || beyond.lowest < walk.lowest;
        return scheduling_list_rank{beyond.link, beyond.last, metal::min(walk.lowest, beyond.lowest), nearer ? (index + 1U) * reach + beyond.away : walk.away};
    };
    each(Steps<2U>(element < count ? ways : 0U), [&](const uint way) {
        const uint row = element * ways + way;
        const scheduling_list_rank own = held[row];
        ranks[row] = fold(Steps<(1U << scheduling_rank_bits) - 1U>(), own, extended, [](const scheduling_list_rank walk) { return walk.link != ~0U; });
    });
}

// --- [SUMS]

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void scheduling_sum_reduce(device uint* const totals [[buffer(0)]],
    const device uint* const values [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    const uint local_group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint lanes [[threads_per_simdgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    threadgroup uint subtotals[group_threads_most_waves];
    threadgroup uint total;
    const uint group = group_at(local_group);
    const auto entries = Block_entries::of(values, count, group * scheduling_group_threads + wave * lanes + lane);
    const uint sum = group_reduced(
        entries.sum(), 0U, &subtotals[0], total, Worker{wave, waves}, [](const uint value) { return metal::simd_sum(value); }, [](const uint held, const uint value) { return held + value; });
    static_cast<void>(wave == 0U && lane == 0U ? (totals[group] = sum) : sum);
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void scheduling_sum_scan(device uint4* const sums [[buffer(0)]],
    const device uint* const values [[buffer(1)]],
    const device uint* const carries [[buffer(2)]],
    constant uint& count [[buffer(3)]],
    const uint local_group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint lanes [[threads_per_simdgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]]) {
    threadgroup uint subtotals[group_threads_most_waves];
    const uint group = group_at(local_group);
    const auto entries = Block_entries::of(values, count, group * scheduling_group_threads + wave * lanes + lane);
    const uint3 within(entries.own.x, entries.own.x + entries.own.y, entries.own.x + entries.own.y + entries.own.z);
    const uint sum = within.z + entries.own.w;
    const uint inner = metal::simd_prefix_exclusive_sum(sum);
    const uint subtotal = metal::simd_sum(sum);
    static_cast<void>(lane == 0U ? (subtotals[wave] = subtotal) : subtotal);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const uint before = carries[group] + metal::simd_sum(lane < wave ? subtotals[lane] : 0U) + inner;
    entries.first <= count ? void(sums[entries.place] = before + uint4(0U, within)) : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void scheduling_kept(
    device uint* const places [[buffer(0)]], const device uint* const sums [[buffer(1)]], constant uint& count [[buffer(2)]]) {
    const uint index = grid_index().x;
    const bool counted = index < count && sums[index + 1U] != sums[index];
    static_cast<void>(counted ? (places[sums[index]] = index) : index);
}

// --- [SORTING]

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void scheduling_sort_count(device uint* const offsets [[buffer(0)]],
    const device uint2* const pairs [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    constant scheduling_sort_round& stated [[buffer(3)]],
    const uint local_group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_threadgroup]]) {
    threadgroup metal::atomic_uint counts[scheduling_sort_digits];
    const uint group = group_at(local_group);
    const scheduling_sort_round round = stated;
    metal::atomic_store_explicit(&counts[lane], 0U, metal::memory_order_relaxed);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(Steps<sort_turns>(), [&](const uint turn) {
        const uint index = group * scheduling_sort_block + turn * scheduling_group_threads + lane;
        const bool held = index < count;
        return histogram_vote(&counts[0], held ? sort_digit(round, pairs[index].x) : 0U, uint(held));
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    offsets[lane * blocks_of(count, scheduling_sort_block) + group] = metal::atomic_load_explicit(&counts[lane], metal::memory_order_relaxed);
}

[[kernel]] void scheduling_sort_offsets(
    device uint* const offsets [[buffer(0)]], constant uint& count [[buffer(1)]], const uint group [[threadgroup_position_in_grid]], const uint lanes [[threads_per_simdgroup]]) {
    const uint digit = grid_group(uint2(group, 0U), uint2(lanes, 1U)).x;
    const uint blocks = blocks_of(count, scheduling_sort_block);
    device uint* const row = offsets + digit * blocks;
    const uint total =
        simd_scan<sort_most_blocks / least_lanes>(blocks, [&](const uint block) { return row[block]; }, [&](const uint block, const uint through) { row[block] = through - row[block]; });
    static_cast<void>(metal::simd_is_first() ? (offsets[scheduling_sort_digits * blocks + digit] = total) : total);
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void scheduling_sort_scatter(device uint2* const sorted [[buffer(0)]],
    const device uint2* const pairs [[buffer(1)]],
    const device uint* const offsets [[buffer(2)]],
    constant uint& count [[buffer(3)]],
    constant scheduling_sort_round& stated [[buffer(4)]],
    const uint local_group [[threadgroup_position_in_grid]],
    const uint index [[thread_index_in_threadgroup]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint lanes [[threads_per_simdgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    threadgroup ushort starts[group_threads_most_waves][scheduling_sort_digits];
    threadgroup uint bases[scheduling_sort_digits];
    ushort ranks[sort_turns];
    const uint group = group_at(local_group);
    const scheduling_sort_round round = stated;
    const uint blocks = blocks_of(count, scheduling_sort_block);
    const auto slot = [&](const uint turn) { return (wave * sort_turns + turn) * lanes + lane; };
    const auto held = [&](const uint at) { return group * scheduling_sort_block + at < count; };
    const auto digit = [&](const uint at) { return sort_digit(round, pairs[group * scheduling_sort_block + at].x); };
    each(Steps<group_threads_most_waves>(waves), [&](const uint each_wave) { starts[each_wave][index] = 0U; });
    each(Steps<1U>(uint(wave == 0U)), [&](const uint) {
        return simd_scan<scheduling_sort_digits>(
            scheduling_sort_digits,
            [&](const uint at) { return offsets[scheduling_sort_digits * blocks + at]; },
            [&](const uint at, const uint through) { bases[at] = through - offsets[scheduling_sort_digits * blocks + at]; });
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(Steps<sort_turns>(), [&](const uint turn) {
        const uint at = slot(turn);
        const bool present = held(at);
        const uint value = present ? digit(at) : 0U;
        const auto alike = matching_lanes(value, present, lanes);
        const uint rank = uint(metal::popcount(metal::extract_bits(alike, 0U, lane)));
        const uint before = starts[wave][value];
        ranks[turn] = ushort(before + rank);
        metal::simdgroup_barrier(metal::mem_flags::mem_threadgroup);
        static_cast<void>(present && rank == 0U ? (starts[wave][value] = ushort(before + uint(metal::popcount(alike)))) : 0U);
        metal::simdgroup_barrier(metal::mem_flags::mem_threadgroup);
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    bases[index] += offsets[index * blocks + group];
    static_cast<void>(fold(Steps<group_threads_most_waves>(waves), 0U, [&](const uint each_wave, const uint start) {
        const uint within = starts[each_wave][index];
        starts[each_wave][index] = ushort(start);
        return start + within;
    }));
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(Steps<sort_turns>(), [&](const uint turn) {
        const uint at = slot(turn);
        const uint value = held(at) ? digit(at) : 0U;
        return held(at) ? (sorted[bases[value] + starts[wave][value] + ranks[turn]] = pairs[group * scheduling_sort_block + at]).x : 0U;
    });
}

// --- [BUCKETS]

[[kernel]] void scheduling_starts(device uint* const starts [[buffer(0)]], const device uint2* const pairs [[buffer(1)]], constant uint& count [[buffer(2)]]) {
    const uint bucket = grid_index().x;
    starts[bucket] = partition_point(0U, count, [&](const uint at) { return pairs[at].x < bucket; });
}
