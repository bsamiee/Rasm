#include <metal_stdlib>

#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/value_scale.h"
#include "graphics/vector/chains.hxx"
#include "graphics/vector/ribbons.h"

#include "frame.h"
#include "series.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint chart_word_bits = uint(sizeof(uint)) * CHAR_BIT;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [BANDS]

struct Band_vertex {
    float4 position [[position]];
    float2 at;
    uint4 paths [[flat]];
};

struct Band_slot {
    packed_float4 piece MEANING("Ends of the piece of this number, across and up, the left one first");
    uint2 keys MEANING("Ordered bits of the start and the end at this place among all starts and all ends");
    uint2 begun MEANING("Pieces of the same 32 numbers whose start, and whose end, lies here or before");
};

struct Band_level {
    uint2 flags MEANING("Starts and ends at 32 places in a row that lie in the upper half of their node");
    uint2 before MEANING("Those of all places before them");
};

namespace graphics::charts {

struct Band_pixel {
    float2 across;
    float center;
    float height;

    MEANING("Share of its height between two pieces that run from side to side of an interval") auto between(const float2 interval, const float4 upper, const float4 lower) const thread -> float {
        const auto cut = [&](const float4 piece) { return metal::mix(float2(piece.y), float2(piece.w), metal::saturate((interval - piece.x) / (piece.z - piece.x))); };
        const auto below = [&](const float2 ends) { return trapezoid_cdf(center + 0.5F * height - metal::min(ends.x, ends.y), float2(height, metal::abs(ends.y - ends.x))); };
        const auto area = [&](const float2 high, const float2 low) { return metal::abs(below(high) - below(low)); };
        const float2 first = cut(upper);
        const float2 last = cut(lower);
        const float2 apart = first - last;
        const auto crossed = [&] {
            const float share = metal::abs(apart.x) / (metal::abs(apart.x) + metal::abs(apart.y));
            const float met = metal::mix(first.x, first.y, share);
            return share * area(float2(first.x, met), float2(last.x, met)) + (1.0F - share) * area(float2(met, first.y), float2(met, last.y));
        };
        return metal::min(apart.x, apart.y) < 0.0F && metal::max(apart.x, apart.y) > 0.0F ? crossed() : area(first, last);
    }

    auto level(const constant chart_band& band) const thread -> float4 {
        const float share = chart_value_share(band.frame.up, band.level);
        return float4(across.x, share, across.y, share);
    }
};

struct Band_edge {
    float4 piece;
    uint next;
    bool lifted;

    auto active() const thread -> bool { return piece.x < piece.z; }
};

MEANING("A line whose joints run one way across the page, read from left to right") struct Band_line {
    const device vector_joint* joints;
    uint count;
    uint first;
    bool reversed;

    static auto of(const device vector_joint* const all, const uint2 path, const thread chart_frame& frame, const float left) -> Band_line {
        const device vector_joint* const joints = all + path.x;
        const auto place = [&](const uint index) { return chart_value_share(frame.across, joints[index].values.x); };
        const bool reversed = place(0U) > place(path.y - 1U);
        const uint after = partition_point(0U, path.y, [&](const uint index) { return place(reversed ? path.y - 1U - index : index) <= left; });
        return {joints, path.y, metal::subsat(after, 1U), reversed};
    }

    MEANING("The next piece of some width, from the one held to the right side of the pixel") auto after(const Band_edge held, const thread chart_frame& frame, const float2 across) const thread
        -> Band_edge {
        const auto read = [&](const uint, const Band_edge last) {
            const device vector_joint& joint = joints[reversed ? count - 1U - last.next : last.next];
            const float2 point = coordinates(frame, float2(joint.values.x, joint.values.y));
            const bool lifted = joint.width < 0.0F;
            const bool leads = last.next > first && !(reversed ? lifted : last.lifted) && last.piece.z < point.x && point.x > across.x;
            return Band_edge{float4(leads ? last.piece.zw : point, point), last.next + 1U, lifted};
        };
        const auto seeking = [&](const Band_edge last) { return !last.active() && last.piece.z < across.y; };
        return fold(Steps<~0U>(metal::subsat(count, held.next)), Band_edge{held.piece.zwzw, held.next, held.lifted}, read, seeking);
    }

    auto entered(const thread chart_frame& frame, const float2 across) const thread -> Band_edge { return after({float4(-INFINITY), first, true}, frame, across); }
};

struct Band_node {
    uint base;
    uint2 prefixes;
    uint preceding;
};

struct Band_cursor {
    uint base;
    uint mask;

    auto number() const thread -> uint { return base + metal::ctz(mask); }

    auto next() const thread -> Band_cursor { return {base, mask & (mask - 1U)}; }
};

MEANING("Pieces of a band that pass over a place, in the order of their joints, found by descending over the bits of their numbers") struct Band_visits {
    const device Band_slot* slots;
    const device Band_level* levels;
    uint samples;
    uint words;

    Band_visits(const device Band_slot* const index, const uint count)
        : slots(index), levels(reinterpret_cast<const device Band_level*>(index + count)), samples(count), words(1U + (count - 1U) / chart_word_bits) {}

    MEANING("How many starts and ends lie at a key or before it") auto prefixes(const uint key, const uint2 from) const thread -> uint2 {
        return uint2(
            partition_point(from.x, samples, [&](const uint at) { return slots[at].keys.x <= key; }), partition_point(from.y, samples, [&](const uint at) { return slots[at].keys.y <= key; }));
    }

    MEANING("Those of the first starts and ends of a node that lie in its upper half") auto risen(const uint bit, const uint base, const uint2 counts) const thread -> uint2 {
        const uint2 last = base + metal::max(counts, 1U) - 1U;
        const device Band_level* const own = levels + size_t(bit) * words;
        const Band_level starts = own[last.x / chart_word_bits];
        const Band_level ends = own[last.y / chart_word_bits];
        const uint2 flags = uint2(starts.flags.x, ends.flags.y) & (uint2(~0U) >> (chart_word_bits - 1U - last % chart_word_bits));
        return metal::select(uint2(0U), uint2(starts.before.x, ends.before.y) + metal::popcount(flags) - base / 2U, counts > 0U);
    }

    MEANING("The 32 numbers that hold a sought one, or the sought rank among all that pass") auto leaf(const uint2 counts, const uint sought, const bool numbered) const thread -> Band_node {
        const uint depth = chart_word_bits - metal::clz(words - 1U);
        return fold(Steps<chart_word_bits>(depth), Band_node{0U, counts, 0U}, [&](const uint level, const Band_node node) {
            const uint bit = depth - 1U - level;
            const uint half_node = chart_word_bits << bit;
            const uint2 upper = risen(bit, node.base, node.prefixes);
            const uint2 lower = node.prefixes - upper;
            const uint passing = lower.x - lower.y;
            const bool later = numbered ? sought - node.base >= half_node : sought - node.preceding >= passing;
            return later ? Band_node{node.base + half_node, upper, node.preceding + passing} : Band_node{node.base, lower, node.preceding};
        });
    }

    auto passing(const Band_node node) const thread -> uint {
        const uint begun = node.prefixes.x > 0U ? slots[node.base + node.prefixes.x - 1U].begun.x : 0U;
        const uint ended = node.prefixes.y > 0U ? slots[node.base + node.prefixes.y - 1U].begun.y : 0U;
        return begun & ~ended;
    }

    auto before(const uint2 counts, const uint number) const thread -> uint {
        const Band_node node = leaf(counts, number, true);
        return node.preceding + metal::popcount(passing(node) & ((1U << (number - node.base)) - 1U));
    }

    auto ranked(const uint2 counts, const uint rank) const thread -> Band_cursor {
        const Band_node node = leaf(counts, rank, false);
        return fold(Steps<chart_word_bits>(rank - node.preceding), Band_cursor{node.base, passing(node)}, [](const uint, const Band_cursor held) { return held.next(); });
    }

    MEANING("Greatest share of the pixel any two pieces hold between them, the first above with the first below, or any piece with a level") auto covered(
        const Band_pixel pixel, const float2 interval, const uint2 counts, const uint separator, const bool fixed, const float4 level) const thread -> float {
        struct Pair {
            Band_cursor upper;
            Band_cursor lower;
            float greatest;
        };

        const uint all = counts.x - counts.y;
        const uint upper = fixed ? all : before(counts, separator);
        return fold(Steps<~0U>(fixed ? all : metal::min(upper, all - upper)), Pair{{0U, 0U}, {0U, 0U}, 0.0F}, [&](const uint rank, const Pair held) {
            const Band_cursor a = held.upper.mask != 0U ? held.upper : ranked(counts, rank);
            const Band_cursor b = fixed || held.lower.mask != 0U ? held.lower : ranked(counts, upper + rank);
            const float area = pixel.between(interval, float4(slots[a.number()].piece), fixed ? level : float4(slots[b.number()].piece));
            return Pair{a.next(), fixed ? b : b.next(), metal::max(held.greatest, area)};
        }).greatest;
    }

    auto operator()(const Band_pixel pixel, const constant chart_band& band, const uint separator) const thread->float {
        struct Sweep {
            uint2 counts;
            uint left;
            float area;
        };

        const bool fixed = band.lower == chart_series_none;
        const float4 level = fixed ? pixel.level(band) : float4(0.0F);
        const uint right = ordered_float(pixel.across.y);
        const auto advanced = [&](const uint, const Sweep held) {
            const uint2 counts = prefixes(held.left, held.counts);
            const uint start = counts.x < samples ? slots[counts.x].keys.x : right;
            const uint end = counts.y < samples ? slots[counts.y].keys.y : right;
            const uint next = metal::min3(start, end, right);
            const float2 interval(float_of(held.left), float_of(next));
            return Sweep{counts, next, held.area + (counts.x > counts.y ? (interval.y - interval.x) * covered(pixel, interval, counts, separator, fixed, level) : 0.0F)};
        };
        const auto pending = [&](const Sweep held) { return held.left < right; };
        const auto swept = [&](const uint, const Sweep held) { return fold(Steps<~0U>(samples), held, advanced, pending); };
        return fold(Steps<2U>(), Sweep{uint2(0U), ordered_float(pixel.across.x), 0.0F}, swept, pending).area;
    }
};

// --- [BUCKETS]

struct Bucket_sum {
    float2 extremes;
    uint2 rows;
    uint2 ends;
    float4 moments;
    float scale;
    uint present;

    static auto none() -> Bucket_sum { return {float2(INFINITY), uint2(~0U), uint2(~0U), float4(0.0F), 0.0F, 0U}; }

    static auto of(const uint row, const float number, const float amplitude, const float excess, const float origin) -> Bucket_sum {
#pragma METAL fp math_mode(safe)
        const float size = metal::max(metal::abs(origin), metal::abs(amplitude));
        const float4 terms = size > 0.0F ? float4(number, excess, excess, amplitude) / size : float4(0.0F);
        return ::present(float3(number, amplitude, excess)) ? Bucket_sum{float2(number, -number), uint2(row), uint2(row, ~row), float4(terms.xy, terms.zw * terms.zw), size, 1U} : none();
    }

    auto scaled(const float size) const thread -> float4 {
        const float ratio = size > 0.0F ? scale / size : 0.0F;
        return moments * float4(float2(ratio), float2(ratio * ratio));
    }

    auto joined(const Bucket_sum other) const thread -> Bucket_sum {
        const float size = metal::max(scale, other.scale);
        const bool2 kept = extremes < other.extremes || (extremes == other.extremes && rows <= other.rows);
        return {metal::select(other.extremes, extremes, kept), metal::select(other.rows, rows, kept), metal::min(ends, other.ends), scaled(size) + other.scaled(size), size, present + other.present};
    }

    auto reduced() const thread -> Bucket_sum {
        const float2 least = metal::simd_min(extremes);
        const float size = metal::simd_max(scale);
        return {least, metal::simd_min(metal::select(uint2(~0U), rows, extremes == least)), metal::simd_min(ends), metal::simd_sum(scaled(size)), size, metal::simd_sum(present)};
    }

    MEANING("Mean, and the mean square root less the size of the origin") auto statistics(const float origin) const thread -> float2 {
#pragma METAL fp math_mode(safe)
        const float4 mean = moments / float(metal::max(present, 1U));
        const float level = scale > 0.0F ? metal::abs(origin) / scale : 0.0F;
        const float root = metal::sqrt(mean.w);
        return present > 0U ? scale * float2(mean.x, level > 0.0F ? (2.0F * level * mean.y + mean.z) / (root + level) : root) : float2(NAN);
    }
};

struct Bucket_line {
    const device chart_bucket* buckets;
    uint count;

    MEANING("One of the four samples each bucket gives a line. An empty one repeats the sample before it, and the last also gives the one after") auto sample(const uint index) const thread
        -> chart_sample {
        const uint bin = index / chart_joints_per_bucket;
        const uint part = index % chart_joints_per_bucket;
        const device chart_bucket& held = buckets[bin];
        const bool last = part == chart_joints_per_bucket - 1U;
        const bool leaves = last && (held.rows > 0U || (bin + 1U == count && held.last.row != ~0U));
        const chart_sample extreme = (part == 1U) == (held.least.row < held.most.row) ? held.least : held.most;
        const chart_sample end = leaves ? held.last : held.first;
        return part == 0U || last || held.rows == 0U ? end : extreme;
    }
};

// --- [ANCHORS]

struct Line_anchors {
    device chart_anchor* next;
    const device chart_anchor* previous;
    chart_buckets plan;

    auto first() const thread -> uint { return chart_buckets_per_anchor - plan.number % chart_buckets_per_anchor; }

    auto count() const thread -> uint { return metal::subsat(plan.count + chart_buckets_per_anchor - 1U, first()) / chart_buckets_per_anchor; }

    auto slot(const uint bin) const thread -> uint { return (plan.number + bin) / chart_buckets_per_anchor % chart_anchors_per_line; }

    auto clear(const Worker worker) const thread -> void {
        each_share<chart_anchors_per_line>(chart_anchors_per_line, worker, [&](const uint at) { next[at] = {}; });
        metal::simdgroup_barrier(metal::mem_flags::mem_device);
    }

    auto save(const uint bin, const float distance) const thread -> void { next[slot(bin)] = {plan.number + bin, plan.size, distance}; }

    MEANING("Moves a line on so the first anchor it shares with the picture before stays where it was") template <uint Most>
    auto align(device float* const distances, const uint length, const bool anchored, const Worker worker) const thread -> void {
        constexpr float farthest = 0x1p20F;
        metal::simdgroup_barrier(metal::mem_flags::mem_device);
        const auto place = [&](const uint at) { return slot(first() + at * chart_buckets_per_anchor); };
        const uint met = metal::simd_min(fold_share<chart_anchors_per_line>(anchored ? count() : 0U, worker, ~0U, [&](const uint at, const uint least) {
            const chart_anchor before = previous[place(at)];
            const chart_anchor now = next[place(at)];
            return now.size > 0.0F && before.number == now.number && before.size == now.size ? metal::min(least, at) : least;
        }));
        const float shift = met != ~0U ? metal::fmod(previous[place(met)].distance - next[place(met)].distance, farthest) : 0.0F;
        metal::simdgroup_barrier(metal::mem_flags::mem_device);
        each_share<Most>(shift != 0.0F ? length : 0U, worker, [&](const uint joint) { distances[joint] += shift; });
        each_share<chart_anchors_per_line>(shift != 0.0F ? count() : 0U, worker, [&](const uint at) {
            device chart_anchor& anchor = next[place(at)];
            anchor.size > 0.0F ? void(anchor.distance += shift) : void();
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

static inline auto sample_at(const device chart_rows& series, const uint row) -> chart_sample {
    return row < series.count ? chart_sample{column_value(series.across, row), column_value(series.up, row), row} : chart_sample{NAN, NAN, ~0U};
}

static inline auto position(const chart_frame frame, const chart_sample sample) -> float2 { return float2(chart_frame_place(frame, sample.across, sample.up)); }

// --- [BUCKETS]

template <typename Read>
static inline auto reduced(const uint length, const Read read) -> Bucket_sum {
    constexpr uint capacity = 1U << 19U;
    const Worker worker = Worker::active();
    return fold_chunks<capacity>(length, Bucket_sum::none(), [&](const uint first, const Steps<capacity> rows, const Bucket_sum held) {
        return held.joined(fold_share<capacity>(rows.count, worker, Bucket_sum::none(), [&](const uint index, const Bucket_sum sum) { return sum.joined(read(first + index)); }));
    }).reduced();
}

MEANING("What a bucket keeps of its rows. A row beside it takes the place of its first or last where it names one") template <typename Read>
static inline auto summary(const Bucket_sum whole, const uint length, const float origin, const uint2 beside, const Read read) -> chart_bucket {
    const uint4 own = whole.present > 0U ? uint4(whole.ends.x, ~whole.ends.y, whole.rows) : uint4(~0U);
    const uint2 ends = metal::select(beside, own.xy, beside == ~0U);
    const float2 values = whole.statistics(origin);
    return {read(ends.x), read(ends.y), read(own.z), read(own.w), values.x, values.y, length, whole.present};
}

// --- [LINES]

static inline auto line_at(const device uint* const offsets, const uint lines, const uint slot) -> uint {
    return partition_point<16U>(0U, lines - 1U, [&](const uint line) { return offsets[line + 1U] <= slot; });
}

static inline auto readings(const chart_sample sample, const device chart_bucket& bucket) -> packed_float4 {
    return packed_float4(sample.across, sample.up, float(sample.row), bucket.present > 0U ? bucket.most.up - bucket.least.up : 0.0F);
}

static inline auto start_run(device vector_ribbon& run, const device vector_ribbon& stated, const uint line, const uint joint, const packed_float4 values) -> void {
    run.path = line;
    run.start = {joint, 0.0F, values};
    run.stroke = stated.stroke;
    run.beneath = stated.beneath;
    run.paint = stated.paint;
    run.beneath_paint = stated.beneath_paint;
    run.identity = stated.identity;
    run.lean = stated.lean;
}

static inline auto run_end(const uint joint, const bool alone, const packed_float4 values) -> vector_ribbon_end { return {alone ? joint : joint - 1U, alone ? 0.0F : 1.0F, values}; }

// --- [BANDS]

MEANING("First joint and joints of both lines of a band, all 0 where it covers nothing") static inline auto band_paths(const device vector_ribbon_path* const paths, const constant chart_band& band)
    -> uint4 {
    const bool fixed = band.lower == chart_series_none;
    const auto extent = [&](const uint line) { return uint2(paths[line].first_joint, paths[line].joint_count); };
    const uint2 upper = band.lower != band.upper ? extent(band.upper) : uint2(0U);
    const uint2 lower = fixed || upper.y < 2U ? uint2(0U) : extent(band.lower);
    return upper.y > 1U && (fixed || lower.y > 1U) ? uint4(upper, lower) : uint4(0U);
}

template <typename Coverage>
static inline auto band_ink(const Band_vertex input, const device field_knot* const knots, const constant chart_band& settings, const Coverage coverage) -> float4 {
#pragma METAL fp math_mode(safe)
    const chart_frame frame = settings.frame;
    const metal::float2x2 moved(metal::dfdx(input.at), metal::dfdy(input.at));
    const float2 shares = shares_at(frame, input.at);
    const metal::float2x2 change(shares_beside(frame, shares, input.at + moved[0]) - shares, shares_beside(frame, shares, input.at + moved[1]) - shares);
    const float2 span = metal::abs(change[0]) + metal::abs(change[1]);
    const float2 sides(-0.5F, 0.5F);
    const float2 height = metal::saturate(shares.y + span.y * sides);
    const float2 width = shares.x + span.x * sides;
    const auto clipped = [&](const float2 interval) {
        const Band_pixel pixel{metal::saturate(interval), 0.5F * (height.x + height.y), height.y - height.x};
        return pixel.across.x < pixel.across.y ? coverage(pixel) : 0.0F;
    };
    const auto wrapped = [&] {
        const float turn = math_tau / metal::abs(frame.sweep);
        return (width.x < 0.0F ? clipped(width + turn) : 0.0F) + (width.y > 1.0F ? clipped(width - turn) : 0.0F);
    };
    const bool seen = metal::all(span > 0.0F) && height.x < height.y;
    const float area = seen ? metal::saturate((clipped(width) + (frame.layout == chart_layout_round ? wrapped() : 0.0F)) / span.x * ((height.y - height.x) / span.y)) : 0.0F;
    const auto drawn = [&] {
        const Value_colors colors = channel_colors(settings.color, knots);
        const float share = shading_value_scale_share_from(colors.scale, frame.up, shares.y);
        const float beside = shading_value_scale_share_from(colors.scale, frame.up, shares.y + span.y);
        return Page(settings.page).ink(colors.over(share, metal::abs(beside - share))) * (area * settings.opacity);
    };
    return area > 0.0F ? drawn() : float4(0.0F);
}

static inline auto ordered_band(const Band_pixel pixel, const constant chart_band& band, const device vector_joint* const joints, const uint4 paths) -> float {
    struct Sweep {
        Band_edge upper;
        Band_edge lower;
        float area;
    };

    const chart_frame frame = band.frame;
    const bool fixed = band.lower == chart_series_none;
    const Band_line upper = Band_line::of(joints, paths.xy, frame, pixel.across.x);
    const Band_line lower = fixed ? upper : Band_line::of(joints, paths.zw, frame, pixel.across.x);
    const Sweep start{upper.entered(frame, pixel.across), fixed ? Band_edge{pixel.level(band), 0U, false} : lower.entered(frame, pixel.across), 0.0F};
    const auto merged = [&](const uint, const Sweep held) {
        const float4 a = held.upper.piece;
        const float4 b = held.lower.piece;
        const float2 interval(metal::max3(pixel.across.x, a.x, b.x), metal::min3(pixel.across.y, a.z, b.z));
        const float area = interval.y > interval.x ? (interval.y - interval.x) * pixel.between(interval, a, b) : 0.0F;
        return Sweep{
            fixed || a.z <= b.z ? upper.after(held.upper, frame, pixel.across) : held.upper, !fixed && b.z <= a.z ? lower.after(held.lower, frame, pixel.across) : held.lower, held.area + area
        };
    };
    return fold(Steps<~0U>(paths.y + paths.w), start, merged, [](const Sweep held) { return held.upper.active() && held.lower.active(); }).area;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [BUCKETS]

[[kernel]] void chart_series_buckets(device chart_bucket* const buckets [[buffer(0)]],
    const device chart_rows* const series [[buffer(1)]],
    const constant chart_buckets& plan [[buffer(2)]],
    const constant chart_frame& frame [[buffer(3)]],
    const constant uint& waveform [[buffer(4)]],
    const uint2 local [[threadgroup_position_in_grid]],
    const uint lanes [[threads_per_simdgroup]]) {
#pragma METAL fp math_mode(safe)
    const uint2 group = grid_group(local, uint2(lanes, 1U));
    const device chart_rows& own = series[group.y];
    const chart_column across = own.across;
    const chart_column up = own.up;
    const float edge = plan.first + float(group.x);
    const auto starting = [&](const float place) {
        return partition_point(0U, own.count, [&](const uint row) { return shading_value_scale_coordinate(frame.across, graphics::charts::column_value(across, row)) / plan.size < place; });
    };
    const uint start = starting(edge);
    const uint length = starting(edge + 1.0F) - start;
    const uint end = start + length;
    const float2 zero(own.up_end.origin);
    const float2 center(up.origin);
    const float origin = waveform != 0U ? graphics::charts::difference(float3(center, 0.0F), zero) : 0.0F;
    const float2 doubled = graphics::charts::two_sum(2.0F * zero.x, -center.x);
    const float2 opposite = graphics::charts::two_sum(doubled.x, doubled.y + (2.0F * zero.y - center.y));
    const float side = origin < 0.0F ? -1.0F : 1.0F;
    const auto observed = [&](const uint index) {
        const float3 parts = graphics::charts::column_parts(up, start + index);
        const float number = graphics::charts::column_value(up, parts);
        const float amplitude = waveform != 0U ? graphics::charts::difference(parts, zero) : number;
        const float excess = origin == 0.0F ? metal::abs(amplitude) : side * amplitude >= 0.0F ? side * number : -side * graphics::charts::difference(parts, opposite);
        return graphics::charts::Bucket_sum::of(start + index, number, amplitude, excess, origin);
    };
    const auto whole = graphics::charts::reduced(length, observed);
    const uint2 beside(group.x == 0U || length == 0U ? start - 1U : ~0U, (group.x + 1U == plan.count || length == 0U) && end < own.count ? end : ~0U);
    const chart_bucket bucket = graphics::charts::summary(whole, length, origin, beside, [&](const uint row) { return graphics::charts::sample_at(own, row); });
    metal::simd_is_first() ? void(buckets[size_t(group.y) * plan.count + group.x] = bucket) : void();
}

[[kernel]] void chart_series_samples(device chart_sample* const samples [[buffer(0)]],
    device uint2* const keys [[buffer(1)]],
    device uint* const points [[buffer(2)]],
    device uint* const starts [[buffer(3)]],
    const device chart_rows* const series [[buffer(4)]],
    const device uint* const offsets [[buffer(5)]],
    const constant chart_buckets& plan [[buffer(6)]],
    const constant chart_frame& frame [[buffer(7)]],
    const constant uint2& lines [[buffer(8)]]) {
#pragma METAL fp math_mode(safe)
    const uint slot = grid_index().x;
    const uint line = graphics::charts::line_at(offsets, lines.x, slot);
    const uint row = slot - offsets[line];
    const auto read = [&](const uint at) {
        const chart_sample sample = graphics::charts::sample_at(series[line], at);
        return chart_sample{sample.across, present(sample.up, present(graphics::charts::position(frame, sample))), sample.row};
    };
    const chart_sample sample = read(row);
    const float bin = metal::floor(shading_value_scale_coordinate(frame.across, sample.across) / plan.size) - plan.first;
    samples[slot] = sample;
    keys[slot] = uint2(bin >= 0.0F && bin < float(plan.count) ? line * plan.count + uint(bin) : lines.x * plan.count, slot);
    const auto mark = [&] {
        const bool drawn = metal::isfinite(sample.up);
        points[slot] = uint(drawn);
        starts[slot] = uint(drawn && (row == 0U || !metal::isfinite(read(row - 1U).up)));
    };
    lines.y != 0U ? mark() : void();
}

[[kernel]] void chart_series_summaries(device chart_bucket* const buckets [[buffer(0)]],
    const device chart_sample* const samples [[buffer(1)]],
    const device uint2* const order [[buffer(2)]],
    const device uint* const starts [[buffer(3)]],
    const constant chart_buckets& plan [[buffer(4)]],
    const uint2 local [[threadgroup_position_in_grid]],
    const uint lanes [[threads_per_simdgroup]]) {
    const uint2 group = grid_group(local, uint2(lanes, 1U));
    const uint line = group.y * plan.count;
    const uint start = starts[line + group.x];
    const uint end = starts[line + group.x + 1U];
    const auto whole = graphics::charts::reduced(end - start, [&](const uint index) {
        const uint slot = order[start + index].y;
        const float number = samples[slot].up;
        return graphics::charts::Bucket_sum::of(slot, number, number, metal::abs(number), 0.0F);
    });
    const uint2 beside(start == end && start > starts[line] ? order[start - 1U].y : ~0U, start == end && end < starts[line + plan.count] ? order[end].y : ~0U);
    const chart_bucket bucket = graphics::charts::summary(whole, end - start, 0.0F, beside, [&](const uint slot) { return slot != ~0U ? chart_sample(samples[slot]) : chart_sample{NAN, NAN, ~0U}; });
    metal::simd_is_first() ? void(buckets[line + group.x] = bucket) : void();
}

// --- [LINES]

[[kernel]] void chart_series_lines(device vector_joint* const joints [[buffer(0)]],
    device float* const distances [[buffer(1)]],
    device metal::packed_uint3* const counts [[buffer(2)]],
    device vector_ribbon* const runs [[buffer(3)]],
    device chart_anchor* const anchors [[buffer(4)]],
    device vector_ribbon_path* const paths [[buffer(5)]],
    const device chart_bucket* const buckets [[buffer(6)]],
    const device chart_anchor* const earlier [[buffer(7)]],
    const device vector_ribbon* const lines [[buffer(8)]],
    const device chart_rows* const series [[buffer(9)]],
    const constant chart_frame& frame [[buffer(10)]],
    const constant chart_buckets& plan [[buffer(11)]],
    const uint2 local [[threadgroup_position_in_grid]],
    const uint lanes [[threads_per_simdgroup]]) {
    constexpr uint most = chart_most_buckets * chart_joints_per_bucket;
    const uint line = grid_group(local, uint2(lanes, 1U)).x;
    const uint length = plan.count * chart_joints_per_bucket;
    const uint first_joint = line * length;
    const uint first_anchor = line * chart_anchors_per_line;
    const chart_frame placed = frame;
    const graphics::charts::Bucket_line own{buckets + size_t(line) * plan.count, plan.count};
    const graphics::charts::Line_anchors phases{anchors + first_anchor, earlier + first_anchor, plan};
    device vector_ribbon* const drawn = runs + size_t(line) * chart_series_runs(plan);
    const Worker worker = Worker::active();
    const auto point = [&](const uint index) { return graphics::charts::position(placed, own.sample(index)); };
    const auto held = [&](const uint index) { return index < length && present(point(index)); };
    const auto marked = [&](const uint index) {
        const bool here = held(index);
        const bool joined = here && index > 0U && held(index - 1U);
        const bool same = joined && own.sample(index).row == own.sample(index - 1U).row;
        const float way = joined && !same ? Path_length::distance(float3(point(index), 0.0F), float3(point(index - 1U), 0.0F)) : 0.0F;
        return float4(way, float(here && !same), float(here && !joined), float(here && !held(index + 1U)));
    };
    phases.clear(worker);
    const float4 total = simd_scan<most>(length, marked, [&](const uint index, const float4 through, const float4 own_marks) {
        const uint bin = index / chart_joints_per_bucket;
        const uint joint = uint(through.y) - 1U;
        const packed_float4 values = graphics::charts::readings(own.sample(index), own.buckets[bin]);
        const auto placed_joint = [&] {
            joints[first_joint + joint] = {packed_float3(point(index), 0.0F), 1.0F, values};
            distances[first_joint + joint] = through.x;
        };
        own_marks.y > 0.0F ? placed_joint() : void();
        own_marks.z > 0.0F ? graphics::charts::start_run(drawn[uint(through.z) - 1U], lines[line], line, joint, values) : void();
        own_marks.w > 0.0F ? void(drawn[uint(through.w) - 1U].end.piece = joint) : void();
        index >= chart_joints_per_bucket&& index % chart_joints_per_bucket == 0U && (plan.number + bin) % chart_buckets_per_anchor == 0U ? phases.save(bin, through.x) : void();
    });
    phases.align<most>(distances + first_joint, uint(total.y), series[line].anchored != 0U, worker);
    each_share<chart_most_buckets / 2U + 2U>(uint(total.z), worker, [&](const uint part) {
        device vector_ribbon& run = drawn[part];
        const uint joint = run.end.piece;
        device vector_joint& last = joints[first_joint + joint];
        run.end = graphics::charts::run_end(joint, joint == run.start.piece, last.values);
        last.width = -last.width;
    });
    const auto published = [&] {
        counts[line] = metal::packed_uint3(uint(total.z), 1U, 1U);
        paths[line] = {first_joint, uint(total.y), 0U};
    };
    metal::simd_is_first() ? published() : void();
}

[[kernel]] void chart_series_compact(device vector_joint* const joints [[buffer(0)]],
    device vector_ribbon* const runs [[buffer(1)]],
    device metal::packed_uint3* const counts [[buffer(2)]],
    device vector_ribbon_path* const paths [[buffer(3)]],
    device uint* const steps [[buffer(4)]],
    const device chart_sample* const samples [[buffer(5)]],
    const device uint2* const keys [[buffer(6)]],
    const device chart_bucket* const buckets [[buffer(7)]],
    const device uint* const offsets [[buffer(8)]],
    const device uint* const points [[buffer(9)]],
    const device uint* const starts [[buffer(10)]],
    const device vector_ribbon* const lines [[buffer(11)]],
    const constant chart_frame& frame [[buffer(12)]],
    const constant chart_buckets& plan [[buffer(13)]],
    const constant uint& count [[buffer(14)]]) {
    const uint slot = grid_index().x;
    const uint line = graphics::charts::line_at(offsets, count, slot);
    const uint base = offsets[line];
    const uint limit = offsets[line + 1U];
    const auto published = [&] {
        paths[line] = {base, points[limit] - points[base], 0U};
        counts[line] = metal::packed_uint3(starts[limit] - starts[base], 1U, 1U);
    };
    const auto placed = [&] {
        const uint joint = points[slot] - points[base];
        const chart_sample sample = samples[slot];
        const float2 point = graphics::charts::position(frame, sample);
        const bool first = starts[slot + 1U] != starts[slot];
        const bool last = slot + 1U == limit || points[slot + 2U] == points[slot + 1U];
        const uint key = metal::min(keys[slot].x, count * plan.count - 1U);
        const packed_float4 values = key == keys[slot].x ? graphics::charts::readings(sample, buckets[key]) : packed_float4(sample.across, sample.up, float(sample.row), 0.0F);
        const float way = first ? 0.0F : Path_length::distance(float3(point, 0.0F), float3(graphics::charts::position(frame, samples[slot - 1U]), 0.0F));
        device vector_ribbon& run = runs[base / 2U + (starts[slot + 1U] - starts[base]) - 1U];
        joints[base + joint] = {packed_float3(point, 0.0F), last ? -1.0F : 1.0F, values};
        steps[base + joint] = Path_length{way, joint == 0U}.stored();
        first ? graphics::charts::start_run(run, lines[line], line, joint, values) : void();
        last ? void(run.end = graphics::charts::run_end(joint, first, values)) : void();
    };
    slot == base ? published() : void();
    points[slot + 1U] != points[slot] ? placed() : void();
}

[[kernel]] void chart_series_anchors(device float* const distances [[buffer(0)]],
    device chart_anchor* const anchors [[buffer(1)]],
    const device chart_bucket* const buckets [[buffer(2)]],
    const device chart_anchor* const earlier [[buffer(3)]],
    const device chart_rows* const series [[buffer(4)]],
    const device vector_ribbon_path* const paths [[buffer(5)]],
    const device uint* const points [[buffer(6)]],
    const constant chart_buckets& plan [[buffer(7)]],
    const uint2 local [[threadgroup_position_in_grid]],
    const uint lanes [[threads_per_simdgroup]]) {
    const uint line = grid_group(local, uint2(lanes, 1U)).x;
    const Worker worker = Worker::active();
    const uint first_anchor = line * chart_anchors_per_line;
    const vector_ribbon_path path = paths[line];
    const device uint* const ranks = points + path.first_joint;
    device float* const own = distances + path.first_joint;
    const graphics::charts::Line_anchors phases{anchors + first_anchor, earlier + first_anchor, plan};
    phases.clear(worker);
    each_share<chart_anchors_per_line>(phases.count(), worker, [&](const uint at) {
        const uint bin = phases.first() + at * chart_buckets_per_anchor;
        const device chart_bucket& bucket = buckets[size_t(line) * plan.count + bin];
        bucket.present > 0U ? phases.save(bin, own[ranks[bucket.first.row] - ranks[0]]) : void();
    });
    phases.align<~0U / least_lanes + 1U>(own, path.joint_count, series[line].anchored != 0U, worker);
}

// --- [VISITS]

[[kernel]] void chart_band_pieces(device Band_slot* const slots [[buffer(0)]],
    device uint2* const starts [[buffer(1)]],
    device uint2* const ends [[buffer(2)]],
    const device vector_ribbon_path* const paths [[buffer(3)]],
    const device vector_joint* const joints [[buffer(4)]],
    const constant chart_band& settings [[buffer(5)]]) {
    const uint number = grid_index().x;
    const uint4 both = graphics::charts::band_paths(paths, settings);
    const bool above = number < both.y;
    const uint2 path = above ? both.xy : both.zw;
    const uint joint = above ? number : number - both.y;
    const auto drawn = [&] {
        const auto point = [&](const uint at) { return graphics::charts::coordinates(settings.frame, float2(joints[at].values.x, joints[at].values.y)); };
        const float2 a = point(path.x + joint);
        const float2 b = point(path.x + joint + 1U);
        return a.x < b.x ? float4(a, b) : float4(b, a);
    };
    const float4 piece = joint + 1U < path.y && joints[path.x + joint].width >= 0.0F ? drawn() : float4(0.0F);
    const uint2 keys = piece.x < piece.z ? uint2(ordered_float(piece.x), ordered_float(piece.z)) : uint2(~0U);
    slots[number].piece = packed_float4(piece);
    starts[number] = uint2(keys.x, number);
    ends[number] = uint2(keys.y, number);
}

[[kernel]] void chart_band_order(
    device Band_slot* const slots [[buffer(0)]], device uint2* const numbers [[buffer(1)]], const device uint2* const starts [[buffer(2)]], const device uint2* const ends [[buffer(3)]]) {
    const uint slot = grid_index().x;
    slots[slot].keys = uint2(starts[slot].x, ends[slot].x);
    numbers[slot] = uint2(starts[slot].y, ends[slot].y);
}

[[kernel]] void chart_band_flags(
    device Band_slot* const slots [[buffer(0)]], device uint* const counts [[buffer(1)]], const device uint2* const numbers [[buffer(2)]], const constant metal::packed_uint3& level [[buffer(3)]]) {
    const uint word = grid_index().x;
    const uint base = word * chart_word_bits;
    const uint2 flags = fold(Steps<chart_word_bits>(metal::min(level.x - base, chart_word_bits)), uint2(0U), [&](const uint lane, const uint2 held) {
        return held | metal::select(uint2(0U), uint2(1U << lane), (numbers[base + lane] & (chart_word_bits << level.z)) != 0U);
    });
    reinterpret_cast<device Band_level*>(slots + level.x)[size_t(level.z) * level.y + word].flags = flags;
    counts[word] = metal::popcount(flags.x);
    counts[level.y + word] = metal::popcount(flags.y);
}

[[kernel]] void chart_band_scatter(device Band_slot* const slots [[buffer(0)]],
    device uint* const sorted [[buffer(1)]],
    const device uint2* const numbers [[buffer(2)]],
    const device uint* const sums [[buffer(3)]],
    const constant metal::packed_uint3& level [[buffer(4)]]) {
    const uint slot = grid_index().x;
    const uint word = slot / chart_word_bits;
    const uint lane = slot % chart_word_bits;
    const uint half_node = chart_word_bits << level.z;
    const uint base = slot & ~(2U * half_node - 1U);
    const uint2 number = numbers[slot];
    const uint2 before(sums[word], sums[level.y + word] - sums[level.y]);
    device Band_level& held = reinterpret_cast<device Band_level*>(slots + level.x)[size_t(level.z) * level.y + word];
    const uint2 risen = before + metal::popcount(held.flags & ((1U << lane) - 1U)) - base / 2U;
    const uint2 target = metal::select(slot - risen, base + half_node + risen, (number & half_node) != 0U);
    lane == 0U ? void(held.before = before) : void();
    sorted[2U * size_t(target.x)] = number.x;
    sorted[2U * size_t(target.y) + 1U] = number.y;
}

[[kernel]] void chart_band_masks(device Band_slot* const slots [[buffer(0)]], const device uint2* const numbers [[buffer(1)]], const constant uint& samples [[buffer(2)]]) {
    const uint base = grid_index().x * chart_word_bits;
    fold(Steps<chart_word_bits>(metal::min(samples - base, chart_word_bits)), uint2(0U), [&](const uint lane, const uint2 held) {
        return slots[base + lane].begun = held | (uint2(1U) << (numbers[base + lane] % chart_word_bits));
    });
}

// --- [BANDS]

[[vertex]] auto chart_band_vertex(const device vector_ribbon_path* const paths [[buffer(0)]], const constant chart_band& settings [[buffer(2)]], const uint corner [[vertex_id]]) -> Band_vertex {
    const uint4 span = graphics::charts::band_paths(paths, settings);
    const auto placed = [&] {
        const chart_frame frame = settings.frame;
        const float2 at = graphics::charts::sector_bounds(chart_sector_over(frame, {packed_float2(0.0F), packed_float2(1.0F)}, chart_edge{}), quad_corner(corner), 0.0F);
        return Band_vertex{graphics::charts::Page(settings.page).at(at), at, span};
    };
    return span.y > 0U ? placed() : Band_vertex{float4(2.0F, 2.0F, 0.0F, 1.0F), float2(0.0F), span};
}

[[fragment]] auto chart_band_fragment(
    const Band_vertex input [[stage_in]], const device field_knot* const knots [[buffer(0)]], const device vector_joint* const joints [[buffer(1)]], const constant chart_band& settings [[buffer(2)]])
    -> float4 {
    return graphics::charts::band_ink(input, knots, settings, [&](const graphics::charts::Band_pixel pixel) { return graphics::charts::ordered_band(pixel, settings, joints, input.paths); });
}

[[fragment]] auto chart_band_visits_fragment(
    const Band_vertex input [[stage_in]], const device field_knot* const knots [[buffer(0)]], const device Band_slot* const slots [[buffer(1)]], const constant chart_band& settings [[buffer(2)]])
    -> float4 {
    const graphics::charts::Band_visits visits(slots, settings.buckets.samples);
    return graphics::charts::band_ink(input, knots, settings, [&](const graphics::charts::Band_pixel pixel) { return visits(pixel, settings, input.paths.y); });
}
