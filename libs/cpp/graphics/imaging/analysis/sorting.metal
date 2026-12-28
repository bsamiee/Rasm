#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/varying.h"
#include "sorting.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint word_bits = CHAR_BIT * sizeof(uint);
constexpr constant uint row_levels = 12U;
constexpr constant uint digit_bits = 8U;
constexpr constant uint radix_turns = radix_block / radix_threads;
constexpr constant uint radix_simdgroups = radix_threads / least_lanes;
constexpr constant uint radix_most_blocks = 1U << 20U;
constexpr constant uint row_most_texels = 1U << 15U;

static_assert(1U << row_levels == sort_row_texels && 1U << digit_bits == radix_digits);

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

static inline auto active_lanes(const bool participates) -> metal::simd_vote::vote_t { return static_cast<metal::simd_vote::vote_t>(metal::simd_ballot(participates)); }

static inline auto matching_lanes(const uint digit, const bool valid, const uint lanes) -> metal::simd_vote::vote_t {
    const auto participating = metal::extract_bits(active_lanes(valid), 0U, lanes);
    return fold(Steps<digit_bits>(), participating, [&](const uint bit, const metal::simd_vote::vote_t alike) {
        const bool raised = ((digit >> bit) & 1U) != 0U;
        const auto votes = active_lanes(raised);
        return alike & (raised ? votes : ~votes);
    });
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [LINES]

[[kernel]] void imaging_sort_keys(metal::texture2d<float, metal::access::write> keys [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> mask [[texture(2)]],
    constant Spans_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(picture);
    const int2 at = int2(position);
    const auto lines = sorting::Lines::over(parameters.angle, extent);
    const auto spans = sorting::Spans::of(parameters, lines.reversed);
    const uint2 pixel = uint2(lines.pixel(at));
    const int line = lines.line(at);
    const float share = metal::is_null_texture(mask) ? 1.0F : coverage_read(mask, shading::sample_position(pixel) / float2(extent));
    const float4 key = share > 0.5F ? spans.key(display_decoded_premultiplied(picture.read(pixel), parameters.encoding), spans.shift(line)) : float4(0.0F);
    const bool starts = at.x > 0 && (line != lines.line(at - int2(1, 0)) || spans.starts(int2(at.x, line)));
    keys.write(float4(key.x, key.y != float(span_place_outside) && starts ? float(span_place_start) : key.y, key.z, float(at.x)), position);
}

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

// --- [MOVES]

[[kernel]] void imaging_sort_moves(
    metal::texture2d<float, metal::access::write> moves [[texture(0)]], metal::texture2d<float, metal::access::read> sorted [[texture(1)]], constant Spans_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const auto lines = sorting::Lines::over(parameters.angle, texture_extent(moves));
    const int2 at = lines.place(int2(position));
    const int2 from = lines.pixel(int2(int(sorted.read(uint2(at)).w), at.y));
    moves.write(float4(float2(from - int2(position)), 1.0F, 0.0F), position);
}

[[kernel]] void imaging_sort_walk(metal::texture2d<float, metal::access::write> moves [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> mask [[texture(2)]],
    metal::texture2d<float> motion [[texture(3)]],
    constant Spans_parameters& parameters [[buffer(0)]],
    constant motion_field& path [[buffer(1)]]) {
    struct Walk {
        float2 at;
        float2 heading;
        uint members;
        bool open;
    };

    constexpr uint half_taps = uint(sort_walk_taps) / 2U;
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(picture);
    const float2 center = shading::sample_position(position);
    const auto spans = sorting::Spans::of(parameters, false);
    const auto field = shading::Motion_reader::over(motion, path, float2(extent));
    const float reach = parameters.length > 0U ? 0.5F * float(parameters.length) : float(half_taps);
    const float stride = metal::max(reach / float(half_taps), 1.0F);
    const Steps<half_taps - 1U> steps(reach / stride);
    const auto ordered = [&](const float2 at) {
        const auto measured = [&] { return spans.order(spans.key(display_decoded_premultiplied(picture.read(uint2(at)), parameters.encoding), 0.0F)); };
        const auto covered = [&] { return metal::is_null_texture(mask) || coverage_read(mask, at / float2(extent)) > 0.5F; };
        return shading::inside_extent(at, extent) && covered() ? measured() : sorting::absent;
    };
    const auto advanced = [&](const float2 at, const float2 before) {
        const auto headed = [&](const float2 point) {
            const float2 way = safe_normalize(field.velocity(point).offset);
            return metal::dot(way, before) < 0.0F ? -way : way;
        };
        const float2 heading = headed(at + 0.5F * stride * headed(at));
        return metal::float2x2(at + stride * heading, heading);
    };
    metal::array<uint, sort_walk_taps> orders;
    const uint own = ordered(center);
    orders[half_taps] = own;
    const float2 heading = safe_normalize(field.velocity(center).offset);
    const auto walked = [&](const int side) {
        return fold(
            steps,
            Walk{center, float(side) * heading, 0U, own != sorting::absent && metal::any(heading != 0.0F)},
            [&](const uint index, const Walk held) {
                const metal::float2x2 next = advanced(held.at, held.heading);
                const uint order = metal::any(next[1] != 0.0F) ? ordered(next[0]) : sorting::absent;
                orders[uint(int(half_taps) + side * (int(index) + 1))] = order;
                return Walk{next[0], next[1], held.members + uint(order != sorting::absent), order != sorting::absent};
            },
            [](const Walk held) { return held.open; })
            .members;
    };
    const uint behind = walked(-1);
    const uint ahead = walked(1);
    const auto moved = [&] {
        const int chosen = sorting::selected([&](const int index) { return orders[uint(index)]; }, int(half_taps - behind), behind + ahead + 1U, behind, own) - int(half_taps);
        const metal::float2x2 start(center, chosen < 0 ? -heading : heading);
        return fold(Steps<half_taps>(uint(metal::abs(chosen))), start, [&](const uint, const metal::float2x2 held) { return advanced(held[0], held[1]); })[0] - center;
    };
    moves.write(float4(behind + ahead > 0U ? moved() : float2(0.0F), 1.0F, 0.0F), position);
}

[[kernel]] void imaging_sorted(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> moves [[texture(2)]],
    constant metal_varying_parameters& share [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 center = shading::sample_position(position);
    const float2 way = varied(share, center / float2(texture_extent(output))) * moves.read(position).xy;
    const bool whole = metal::all(way == metal::rint(way));
    output.write(whole ? clamped(picture, int2(position) + int2(way)) : bilinear(picture, center + way, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp), position);
}

// --- [RADIX_SORT]

[[kernel, required_threads_per_threadgroup(radix_threads, 1, 1)]] void imaging_radix_count(const device uint2* keys [[buffer(0)]],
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

[[kernel]] void imaging_radix_offsets(device uint* offsets [[buffer(1)]], constant Radix_pass& settings [[buffer(2)]], const uint digit [[threadgroup_position_in_grid]]) {
    const uint blocks = radix_blocks(settings);
    device uint* const row = offsets + digit * blocks;
    const uint total =
        simd_scan<radix_most_blocks / least_lanes>(blocks, [&](const uint block) { return row[block]; }, [&](const uint block, const uint through) { row[block] = through - row[block]; });
    static_cast<void>(metal::simd_is_first() ? (offsets[radix_digits * blocks + digit] = total) : total);
}

[[kernel, required_threads_per_threadgroup(radix_threads, 1, 1)]] void imaging_radix_scatter(const device uint2* keys [[buffer(0)]],
    const device uint* offsets [[buffer(1)]],
    constant Radix_pass& settings [[buffer(2)]],
    device uint2* sorted [[buffer(3)]],
    const uint group [[threadgroup_position_in_grid]],
    const uint index [[thread_index_in_threadgroup]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint lanes [[threads_per_simdgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    threadgroup uint starts[radix_simdgroups][radix_digits];
    threadgroup uint bases[radix_digits];
    threadgroup ushort ranks[radix_block];
    const Radix_pass pass = settings;
    const uint blocks = radix_blocks(pass);
    const auto slot = [&](const uint turn) { return (wave * radix_turns + turn) * lanes + lane; };
    const auto held = [&](const uint at) { return group * radix_block + at < pass.count; };
    const auto digit = [&](const uint at) { return radix_digit(pass, keys[group * radix_block + at].x); };
    each(Steps<radix_simdgroups>(waves), [&](const uint each_wave) { starts[each_wave][index] = 0U; });
    each(Steps<1U>(uint(wave == 0U)), [&](const uint) {
        return simd_scan<radix_digits>(
            radix_digits, [&](const uint at) { return offsets[radix_digits * blocks + at]; }, [&](const uint at, const uint through) { bases[at] = through - offsets[radix_digits * blocks + at]; });
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(Steps<radix_turns>(), [&](const uint turn) {
        const uint at = slot(turn);
        const bool present = held(at);
        const uint value = present ? digit(at) : 0U;
        const auto alike = matching_lanes(value, present, lanes);
        const uint rank = uint(metal::popcount(metal::extract_bits(alike, 0U, lane)));
        const uint before = starts[wave][value];
        ranks[at] = ushort(before + rank);
        metal::simdgroup_barrier(metal::mem_flags::mem_threadgroup);
        static_cast<void>(present && rank == 0U ? (starts[wave][value] = before + uint(metal::popcount(alike))) : 0U);
        metal::simdgroup_barrier(metal::mem_flags::mem_threadgroup);
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    static_cast<void>(fold(Steps<radix_simdgroups>(waves), bases[index] + offsets[index * blocks + group], [&](const uint each_wave, const uint start) {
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
