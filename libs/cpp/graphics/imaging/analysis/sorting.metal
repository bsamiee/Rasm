#include "graphics/imaging/analysis/sorting.h"
#include "graphics/shading/color.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/numerics/reduction.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint word_bits = CHAR_BIT * sizeof(uint);
constexpr constant uint row_levels = 12U;
constexpr constant uint digit_bits = 8U;
constexpr constant uint radix_turns = radix_block / radix_threads;
constexpr constant uint radix_waves = 16U;
constexpr constant uint radix_most_blocks = 1U << 20U;

static_assert(1U << row_levels == sort_row_texels && 1U << digit_bits == radix_digits);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto active_lanes(const bool held) -> uint { return uint(static_cast<metal::simd_vote::vote_t>(metal::simd_ballot(held))); }

static inline auto lanes_alike(const uint digit, const bool held) -> uint {
    return fold(Steps<digit_bits>(), active_lanes(held), [&](const uint bit, const uint alike) {
        const bool raised = ((digit >> bit) & 1U) != 0U;
        const uint votes = active_lanes(raised);
        return alike & (raised ? votes : ~votes);
    });
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [ROWS]

[[kernel]] void spans(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]], constant Spans_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 stored = input.read(position);
    const float3 axis = float3(parameters.axis);
    const float3 weights = float3(parameters.luminance);
    const bool hue = metal::all(axis == float3(1.0F, 0.0F, 0.0F));
    const auto keyed = [&] {
        const auto coordinates = [&] {
            const float3 hsy = to_hsy(unpremultiply_translucent(stored).rgb, weights, parameters.style);
            return metal::dot(axis, metal::select(hsy, float3(0.0F), axis == 0.0F));
        };
        const float key = hue ? hexcone_hue(stored.rgb) : metal::all(axis == float3(0.0F, 0.0F, 1.0F)) ? metal::dot(stored.rgb, weights) / translucency(stored.a) : coordinates();
        const auto jittered = [&] { return metal::fma(-parameters.jitter, 2.0F * unit_draws(int4(0, int(position.y), 0, 0), seeded(parameters.seed)).x - 1.0F, key); };
        const float shifted = parameters.jitter > 0.0F ? jittered() : key;
        const float metric = hue ? metal::fract(shifted) : shifted;
        const bool wrapped = parameters.low > parameters.high;
        const bool descending = parameters.descending != 0U;
        const bool2 within(metric >= parameters.low, metric <= parameters.high);
        const bool member = wrapped ? metal::any(within) : metal::all(within);
        const bool later = wrapped && (within.x == descending);
        return metal::isfinite(metric) ? float4(descending ? -metric : metric, float(member), float(later), 0.0F) : float4(0.0F);
    };
    output.write(stored.a > 0.0F && present(stored) ? keyed() : float4(0.0F), position);
}

[[kernel]] void sort_rows(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> input [[texture(1)]],
    const metal::texture2d<float, metal::access::read> keys [[texture(2)]],
    constant int& channel [[buffer(0)]],
    threadgroup uint2* const row [[threadgroup(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint2 dimensions [[threads_per_threadgroup]]) {
    const uint threads = dimensions.x * dimensions.y;
    const uint width = input.get_width();
    const uint levels = metal::min(word_bits - metal::clz(metal::max(width, 2U) - 1U), row_levels);
    const uint size = 1U << levels;
    const uint shift = word_bits + levels;
    const ulong carried = (4UL << shift) - 1UL;
    each_share<sort_row_texels>(size, lane, threads, [&](const uint x) {
        const float4 value = x < width ? keys.read(uint2(x, group.y)) : float4(0.0F);
        const bool member = x < width && (channel != 0 || value.y != 0.0F);
        const uint phase = uint(channel == 0 && value.z != 0.0F);
        const uint segment = (member ? 0U : (x + 1U) << 2U) | (uint(member) << 1U) | phase;
        const uint rank = ordered_float(channel == 0 ? value.x : value[metal::abs(channel) - 1]);
        row[x] = as_type<uint2>((ulong(segment) << shift) | (ulong(channel < 0 ? ~rank : rank) << levels) | ulong(x));
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(Steps<row_levels>(channel == 0 ? levels : 0U), [&](const uint level) {
        const uint offset = 1U << level;
        each_share<sort_row_texels>(size / 2U, lane, threads, [&](const uint k) {
            const uint mid = 2U * (k & ~(offset - 1U)) + offset;
            const uint x = mid + (k & (offset - 1U));
            const ulong key = as_type<ulong>(row[x]);
            const ulong prefix = as_type<ulong>(row[mid - 1U]);
            row[x] = as_type<uint2>(metal::max(prefix & ~carried, key & ~carried) | (key & carried));
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    });
    each(Steps<row_levels>(levels), [&](const uint level) {
        const uint block = 2U << level;
        each(Steps<row_levels>(level + 1U), [&](const uint step) {
            const uint gap = block >> (step + 1U);
            each_share<sort_row_texels>(size / 2U, lane, threads, [&](const uint k) {
                const uint x = k + (k & ~(gap - 1U));
                const uint2 a = row[x];
                const uint2 b = row[x + gap];
                const bool swap = (as_type<ulong>(a) > as_type<ulong>(b)) == ((x & block) == 0U);
                row[x] = swap ? b : a;
                row[x + gap] = swap ? a : b;
            });
            metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        });
    });
    each_share<sort_row_texels>(width, lane, threads, [&](const uint x) { output.write(input.read(uint2(uint(as_type<ulong>(row[x])) & (size - 1U), group.y)), uint2(x, group.y)); });
}

[[kernel]] void normal_scores(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> ranks [[texture(1)]]) {
    const uint2 position = grid_position();
    output.write(normal_quantile_from_tail(ranks.read(position)), position);
}

// --- [KEYS]

[[kernel, required_threads_per_threadgroup(radix_threads, 1, 1)]] void radix_count(const device uint2* keys [[buffer(0)]],
    device uint* offsets [[buffer(1)]],
    constant Radix_pass& settings [[buffer(2)]],
    const uint group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_threadgroup]]) {
    threadgroup metal::atomic_uint counts[radix_digits];
    const Radix_pass pass = settings;
    metal::atomic_store_explicit(&counts[lane], 0U, metal::memory_order_relaxed);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(Steps<radix_turns>(), [&](const uint turn) {
        const uint index = group * radix_block + turn * radix_threads + lane;
        const bool held = index < pass.count;
        return histogram_vote(&counts[0], held ? radix_digit(pass, keys[index].x) : 0U, uint(held));
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    offsets[lane * radix_blocks(pass) + group] = metal::atomic_load_explicit(&counts[lane], metal::memory_order_relaxed);
}

[[kernel]] void radix_offsets(device uint* offsets [[buffer(1)]], constant Radix_pass& settings [[buffer(2)]], const uint digit [[threadgroup_position_in_grid]]) {
    const uint blocks = radix_blocks(settings);
    device uint* const row = offsets + digit * blocks;
    const uint total = simd_scan<radix_most_blocks>(blocks, [&](const uint block) { return row[block]; }, [&](const uint block, const uint through) { row[block] = through - row[block]; });
    static_cast<void>(metal::simd_is_first() ? (offsets[radix_digits * blocks + digit] = total) : total);
}

[[kernel, required_threads_per_threadgroup(radix_threads, 1, 1)]] void radix_scatter(const device uint2* keys [[buffer(0)]],
    const device uint* offsets [[buffer(1)]],
    constant Radix_pass& settings [[buffer(2)]],
    device uint2* sorted [[buffer(3)]],
    const uint group [[threadgroup_position_in_grid]],
    const uint index [[thread_index_in_threadgroup]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint lanes [[threads_per_simdgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    threadgroup uint starts[radix_waves][radix_digits];
    threadgroup uint bases[radix_digits];
    threadgroup ushort ranks[radix_block];
    const Radix_pass pass = settings;
    const uint blocks = radix_blocks(pass);
    const auto slot = [&](const uint turn) { return (wave * radix_turns + turn) * lanes + lane; };
    const auto held = [&](const uint at) { return group * radix_block + at < pass.count; };
    const auto digit = [&](const uint at) { return radix_digit(pass, keys[group * radix_block + at].x); };
    each(Steps<radix_waves>(waves), [&](const uint each_wave) { starts[each_wave][index] = 0U; });
    each(Steps<1U>(uint(wave == 0U)), [&](const uint) {
        return simd_scan<radix_digits>(
            radix_digits, [&](const uint at) { return offsets[radix_digits * blocks + at]; }, [&](const uint at, const uint through) { bases[at] = through - offsets[radix_digits * blocks + at]; });
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(Steps<radix_turns>(), [&](const uint turn) {
        const uint at = slot(turn);
        const bool present = held(at);
        const uint value = present ? digit(at) : 0U;
        const uint alike = lanes_alike(value, present);
        const uint rank = metal::popcount(alike & ((1U << lane) - 1U));
        const uint before = starts[wave][value];
        ranks[at] = ushort(before + rank);
        metal::simdgroup_barrier(metal::mem_flags::mem_threadgroup);
        static_cast<void>(present && rank == 0U ? (starts[wave][value] = before + metal::popcount(alike)) : 0U);
        metal::simdgroup_barrier(metal::mem_flags::mem_threadgroup);
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    static_cast<void>(fold(Steps<radix_waves>(waves), bases[index] + offsets[index * blocks + group], [&](const uint each_wave, const uint start) {
        const uint count = starts[each_wave][index];
        starts[each_wave][index] = start;
        return start + count;
    }));
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(Steps<radix_turns>(), [&](const uint turn) {
        const uint at = slot(turn);
        return held(at) ? (sorted[starts[wave][digit(at)] + ranks[at]] = keys[group * radix_block + at]).x : 0U;
    });
}
