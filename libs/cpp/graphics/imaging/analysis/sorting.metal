#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/numerics/special_functions.h"
#include "sorting.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint word_bits = CHAR_BIT * sizeof(uint);
constexpr constant uint row_levels = 12U;
constexpr constant uint row_most_texels = 1U << 15U;

static_assert(1U << row_levels == sort_row_texels);

// --- [TYPES] ---------------------------------------------------------------------------

struct Row_key {
    uint rank;
    uint place;
    bool opens;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto row_key(const float4 value, const int channel) -> Row_key {
    const bool spanned = channel == 0;
    const bool member = !spanned || value.y != float(span_place_outside);
    const uint rank = ordered_float(spanned ? value.x : value[metal::abs(channel) - 1]);
    return {channel < 0 ? ~rank : rank, (uint(member) << 1U) | uint(spanned && value.z != 0.0F), !member || (spanned && value.y == float(span_place_start))};
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [ROWS]

[[kernel]] void imaging_sort_rows(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> input [[texture(1)]],
    const metal::texture2d<float, metal::access::read> keys [[texture(2)]],
    constant int& channel [[buffer(0)]],
    threadgroup uint2* const row [[threadgroup(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint2 dimensions [[threads_per_threadgroup]]) {
    const Worker worker{lane, dimensions.x * dimensions.y};
    const uint row_index = grid_group(group, dimensions).y;
    const uint width = input.get_width();
    const uint levels = metal::min(word_bits - metal::clz(metal::max(width, 2U) - 1U), row_levels);
    const uint size = 1U << levels;
    const uint shift = word_bits + levels;
    const ulong carried = (4UL << shift) - 1UL;
    each_share<sort_row_texels>(size, worker, [&](const uint x) {
        const Row_key key = row_key(x < width ? keys.read(uint2(x, row_index)) : float4(0.0F), channel);
        const uint segment = (key.opens || x >= width ? (x + 1U) << 2U : 0U) | key.place;
        row[x] = as_type<uint2>((ulong(segment) << shift) | (ulong(key.rank) << levels) | ulong(x));
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(Steps<row_levels>(channel == 0 ? levels : 0U), [&](const uint level) {
        const uint offset = 1U << level;
        each_share<sort_row_texels>(size / 2U, worker, [&](const uint k) {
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
            each_share<sort_row_texels>(size / 2U, worker, [&](const uint k) {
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
    each_share<sort_row_texels>(width, worker, [&](const uint x) { output.write(input.read(uint2(uint(as_type<ulong>(row[x])) & (size - 1U), row_index)), uint2(x, row_index)); });
}

[[kernel]] void imaging_row_ranks(const metal::texture2d<float, metal::access::read> keys [[texture(0)]],
    device uint2* const pairs [[buffer(0)]],
    device uint* const runs [[buffer(1)]],
    constant int& channel [[buffer(2)]],
    const uint row [[threadgroup_position_in_grid]]) {
    const uint width = keys.get_width();
    const uint first = row * width;
    const auto key_at = [&](const uint x) { return row_key(keys.read(uint2(x, row)), channel); };
    static_cast<void>(simd_scan<row_most_texels / least_lanes>(
        width,
        [&](const uint x) { return uint(x == 0U || key_at(x).opens); },
        [&](const uint x, const uint through) {
            const Row_key key = key_at(x);
            pairs[first + x] = uint2(key.rank, first + x);
            runs[first + x] = ((first + through - 1U) << 2U) | key.place;
        }));
}

[[kernel]] void imaging_row_runs(device uint2* const pairs [[buffer(0)]], const device uint* const runs [[buffer(1)]], const uint index [[thread_position_in_grid]]) {
    pairs[index].x = runs[pairs[index].y];
}

[[kernel]] void imaging_row_texels(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const metal::texture2d<float, metal::access::read> input [[texture(1)]], const device uint2* const pairs [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint width = input.get_width();
    const uint place = pairs[position.y * width + position.x].y;
    output.write(input.read(uint2(place % width, place / width)), position);
}

[[kernel]] void imaging_normal_scores(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> ranks [[texture(1)]]) {
    const uint2 position = grid_position();
    output.write(normal_quantile_from_tail(ranks.read(position)), position);
}
