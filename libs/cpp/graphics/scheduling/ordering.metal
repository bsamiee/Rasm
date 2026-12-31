#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"

#include "ordering.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint sum_lanes = uint(sizeof(uint4) / sizeof(uint));
constexpr constant uint group_threads_most_waves = scheduling_group_threads / least_lanes;
constexpr constant uint sort_turns = scheduling_sort_block / scheduling_group_threads;
constexpr constant uint sort_most_blocks = ~0U / scheduling_sort_block + 1U;

static_assert(scheduling_sum_block == scheduling_group_threads * sum_lanes && scheduling_sort_digits == scheduling_group_threads && group_threads_most_waves <= least_lanes);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto group_at(const uint local) -> uint { return grid_group(uint2(local, 0U), uint2(scheduling_group_threads, 1U)).x; }

static inline auto sort_blocks(const uint count) -> uint { return 1U + metal::subsat(count, 1U) / scheduling_sort_block; }

static inline auto sum_entries(const device uint* const values, const uint count, const uint place) -> uint4 {
    const uint first = place * sum_lanes;
    const auto tail = [&] { return lanes_of<int(sum_lanes), uint>([&](const int offset) { return first + uint(offset) < count ? values[first + uint(offset)] : 0U; }); };
    return place < count / sum_lanes ? uint4(reinterpret_cast<const device metal::packed_uint4*>(values)[place]) : tail();
}

[[gnu::always_inline]] static inline auto group_prefix(threadgroup uint (&subtotals)[group_threads_most_waves], const Ranked<uint> rank, const uint wave, const uint lane, const uint limit) -> uint {
    lane == 0U ? void(subtotals[wave] = rank.total) : void();
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    return rank.before + (limit > 0U ? metal::simd_sum(lane < limit ? subtotals[lane] : 0U) : 0U);
}

static inline auto matching_lanes(const uint digit, const bool valid, const uint lanes, const uint mask) -> metal::simd_vote::vote_t {
    const auto voted = [](const bool flag) { return static_cast<metal::simd_vote::vote_t>(metal::simd_ballot(flag)); };
    const uint bits = metal::popcount(mask);
    return fold(Steps<scheduling_sort_digit_bits>(bits), metal::extract_bits(voted(valid), 0U, lanes), [&](const uint bit, const metal::simd_vote::vote_t alike) {
        const bool raised = ((digit >> bit) & 1U) != 0U;
        const auto votes = voted(raised);
        return alike & (raised ? votes : ~votes);
    });
}

static inline auto sort_digit(const scheduling_sort_round round, const uint key) -> uint { return (round.descending != 0U ? ~key : key) >> round.shift & round.mask; }

static inline auto sort_steps(const uint count, const uint first, const uint stride) -> Steps<sort_turns> { return Steps<sort_turns>(Worker{0U, stride}.share(metal::subsat(count, first))); }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [COUNTS]

[[kernel]] void scheduling_bounded_count(device uint& bounded [[buffer(0)]], constant uint& count [[buffer(1)]], constant uint& capacity [[buffer(2)]]) { bounded = metal::min(count, capacity); }

[[kernel]] void scheduling_groups(device metal::packed_uint3& groups [[buffer(0)]], constant uint& count [[buffer(1)]], constant uint2& block [[buffer(2)]]) {
    groups = metal::packed_uint3(metal::addsat(1U, metal::subsat(count, block.y) / block.x), 1U, 1U);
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
        ranks[row] = fold(Steps<(1U << scheduling_rank_bits) - 1U>(), held[row], extended, [](const scheduling_list_rank walk) { return walk.link != ~0U; });
    });
}

// --- [SUMS]

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void scheduling_sum_reduce(device uint* const totals [[buffer(0)]],
    const device uint* const values [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    const uint local_group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint index [[thread_index_in_threadgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    threadgroup uint subtotals[group_threads_most_waves];
    const uint group = group_at(local_group);
    const uint4 own = sum_entries(values, count, group * scheduling_group_threads + index);
    const uint total = group_prefix(subtotals, {0U, metal::simd_sum((own.x + own.y) + (own.z + own.w))}, wave, lane, wave == 0U ? waves : 0U);
    wave == 0U && lane == 0U ? void(totals[group] = total) : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void scheduling_sum_scan(device uint* const sums [[buffer(0)]],
    const device uint* const values [[buffer(1)]],
    const device uint* const carries [[buffer(2)]],
    constant uint& count [[buffer(3)]],
    const uint local_group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint lanes [[threads_per_simdgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]]) {
    threadgroup uint subtotals[group_threads_most_waves];
    const uint group = group_at(local_group);
    const uint place = group * scheduling_group_threads + wave * lanes + lane;
    const uint4 own = sum_entries(values, count, place);
    const uint3 within(own.x, own.x + own.y, own.x + own.y + own.z);
    const uint before = carries[group] + group_prefix(subtotals, simd_ranked(within.z + own.w), wave, lane, wave);
    const uint4 prefixes = before + uint4(0U, within);
    const uint last = count / sum_lanes;
    const uint words = place < last ? sum_lanes : place == last ? count % sum_lanes + 1U : 0U;
    words == sum_lanes ? void(reinterpret_cast<device metal::packed_uint4*>(sums)[place] = metal::packed_uint4(prefixes))
                       : void(each(Steps<sum_lanes - 1U>(words), [&](const uint offset) { sums[place * sum_lanes + offset] = prefixes[offset]; }));
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void scheduling_kept(
    device uint* const places [[buffer(0)]], const device uint* const sums [[buffer(1)]], constant uint& count [[buffer(2)]]) {
    const uint index = grid_index().x;
    const uint place = index < count ? sums[index] : 0U;
    index < count&& sums[index + 1U] != place ? void(places[place] = index) : void();
}

// --- [SORTING]

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void scheduling_sort_count(device uint* const offsets [[buffer(0)]],
    const device uint2* const pairs [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    constant scheduling_sort_round& stated [[buffer(3)]],
    const uint local_group [[threadgroup_position_in_grid]],
    const uint index [[thread_index_in_threadgroup]]) {
    threadgroup metal::atomic_uint counts[scheduling_sort_digits];
    const uint group = group_at(local_group);
    const scheduling_sort_round round = stated;
    const uint digits = round.mask + 1U;
    const uint first = group * scheduling_sort_block;
    tallied(counts, digits, {index, scheduling_group_threads}, [&](const auto bins) {
        return each(sort_steps(count, first, scheduling_group_threads), [&](const uint turn) {
            const uint at = first + turn * scheduling_group_threads + index;
            const bool held = at < count;
            return histogram_vote(bins, held ? sort_digit(round, pairs[at].x) : 0U, uint(held));
        });
    });
    group == 0U && index == 0U ? void(offsets[0] = count) : void();
    index < digits ? void(offsets[1U + index * sort_blocks(count) + group] = metal::atomic_load_explicit(&counts[index], metal::memory_order_relaxed)) : void();
}

[[kernel]] void scheduling_sort_offsets(device uint* const offsets [[buffer(0)]], const uint group [[threadgroup_position_in_grid]], const uint lanes [[threads_per_simdgroup]]) {
    const uint digit = grid_group(uint2(group, 0U), uint2(lanes, 1U)).x;
    const uint blocks = sort_blocks(offsets[0]);
    device uint* const row = offsets + 1U + digit * blocks;
    simd_scan<sort_most_blocks / least_lanes>(blocks, [&](const uint block) { return row[block]; }, [&](const uint block, const uint through, const uint) { row[block] = through; });
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void scheduling_sort_scatter(device uint2* const sorted [[buffer(0)]],
    const device uint2* const pairs [[buffer(1)]],
    const device uint* const offsets [[buffer(2)]],
    constant scheduling_sort_round& stated [[buffer(3)]],
    const uint local_group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint lanes [[threads_per_simdgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    threadgroup ushort starts[group_threads_most_waves][scheduling_sort_digits];
    threadgroup uint bases[scheduling_sort_digits];
    threadgroup uint subtotals[group_threads_most_waves];
    ushort ranks[sort_turns];
    const uint group = group_at(local_group);
    const uint count = offsets[0];
    const scheduling_sort_round round = stated;
    const uint digits = round.mask + 1U;
    const uint index = wave * lanes + lane;
    const uint wave_first = group * scheduling_sort_block + wave * sort_turns * lanes;
    const auto turns = sort_steps(count, wave_first, lanes);
    each_share<scheduling_sort_digits / least_lanes>(digits, {lane, lanes}, [&](const uint digit) { starts[wave][digit] = 0U; });
    metal::simdgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(turns, [&](const uint turn) {
        const uint at = wave_first + turn * lanes + lane;
        const bool present = at < count;
        const uint value = present ? sort_digit(round, pairs[at].x) : 0U;
        const auto alike = matching_lanes(value, present, lanes, round.mask);
        const uint leader = present ? uint(metal::ctz(alike)) : lane;
        const bool leads = present && leader == lane;
        const uint before = leads ? starts[wave][value] : 0U;
        leads ? void(starts[wave][value] = ushort(before + uint(metal::popcount(alike)))) : void();
        ranks[turn] = ushort(metal::simd_shuffle(before, ushort(leader)) + uint(metal::popcount(metal::extract_bits(alike, 0U, lane))));
        metal::simdgroup_barrier(metal::mem_flags::mem_threadgroup);
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const uint local = fold(Steps<group_threads_most_waves>(index < digits ? waves : 0U), 0U, [&](const uint each_wave, const uint start) {
        const uint within = starts[each_wave][index];
        starts[each_wave][index] = ushort(start);
        return start + within;
    });
    const uint blocks = sort_blocks(count);
    const uint total = blocks > 1U && index < digits ? offsets[(index + 1U) * blocks] : local;
    const uint prior = group > 0U && index < digits ? offsets[index * blocks + group] : 0U;
    bases[index] = group_prefix(subtotals, simd_ranked(total), wave, lane, wave) + prior;
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(turns, [&](const uint turn) {
        const uint at = wave_first + turn * lanes + lane;
        const auto placed = [&] {
            const uint2 item = pairs[at];
            const uint value = sort_digit(round, item.x);
            sorted[bases[value] + starts[wave][value] + ranks[turn]] = item;
        };
        at < count ? placed() : void();
    });
}

// --- [BUCKETS]

[[kernel]] void scheduling_starts(device uint* const starts [[buffer(0)]], const device uint2* const pairs [[buffer(1)]], constant uint& count [[buffer(2)]]) {
    const uint bucket = grid_index().x;
    starts[bucket] = partition_point(0U, count, [&](const uint at) { return pairs[at].x < bucket; });
}
