#include <metal_stdlib>

#include "frame.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/value_scale.h"
#include "graphics/vector/ribbons.h"
#include "series.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Band_vertex {
    float4 position [[position]];
    float2 at;
};

struct Bucket_sum {
    float2 extremes;
    uint2 rows;
    uint2 ends;
    float2 sums;
    uint present;

    static auto none() -> Bucket_sum { return {float2(INFINITY), uint2(~0U), uint2(~0U), float2(0.0F), 0U}; }

    auto joined(const Bucket_sum other) const thread -> Bucket_sum {
        const bool2 kept = extremes < other.extremes || (extremes == other.extremes && rows <= other.rows);
        return {metal::select(other.extremes, extremes, kept), metal::select(other.rows, rows, kept), metal::min(ends, other.ends), sums + other.sums, present + other.present};
    }

    auto reduced() const thread -> Bucket_sum {
        const float2 least = metal::simd_min(extremes);
        return {least, metal::simd_min(metal::select(uint2(~0U), rows, extremes == least)), metal::simd_min(ends), metal::simd_sum(sums), metal::simd_sum(present)};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace graphics::charts {

static inline auto sample_at(const device chart_rows& series, const uint row) -> chart_sample {
    const bool held = row < series.count;
    return {held ? column_value(series.across, row) : NAN, held ? column_value(series.up, row) : NAN, row};
}

struct Bucket_line {
    const device chart_bucket* buckets;
    chart_buckets plan;
    shading_value_scale scale;
    uint series;

    auto place(const float across) const thread -> float { return shading_value_scale_coordinate(scale, across) / plan.size - plan.first; }

    auto bucket(const float index) const thread -> const device chart_bucket& { return buckets[size_t(series) * plan.count + uint(metal::clamp(index, 0.0F, float(plan.count - 1U)))]; }

    auto at(const float across) const thread -> float {
        const float index = metal::floor(place(across));
        const device chart_bucket& own = bucket(index);
        const auto before = [&] {
            const device chart_bucket& held = bucket(index - 1.0F);
            return held.rows > 0U ? held.last : held.first;
        };
        const auto after = [&] {
            const device chart_bucket& held = bucket(index + 1.0F);
            return held.rows > 0U ? held.first : held.last;
        };
        const auto between = [&](const chart_sample from, const chart_sample to) { return metal::mix(from.up, to.up, metal::saturate(safe_div(across - from.across, to.across - from.across))); };
        const chart_sample first = own.first;
        const chart_sample last = own.last;
        const auto inside = [&] { return across < first.across ? between(before(), first) : across > last.across ? between(last, after()) : between(first, last); };
        return own.rows == 0U ? between(first, last) : own.present == 0U ? NAN : inside();
    }

    auto reach(const float2 across) const thread -> float2 {
        constexpr uint most = 8U;
        const float2 places(place(across.x), place(across.y));
        const float2 middles = metal::ceil(float2(metal::min(places.x, places.y), metal::max(places.x, places.y)) - 0.5F);
        const float2 ends(at(across.x), at(across.y));
        const float2 start(metal::precise::fmin(ends.x, ends.y), metal::precise::fmax(ends.x, ends.y));
        return fold(Steps<most>(metal::max(middles.y - middles.x, 0.0F)), start, [&](const uint step, const float2 held) {
            const device chart_bucket& own = bucket(middles.x + float(step));
            return own.present > 0U ? float2(metal::precise::fmin(held.x, own.least.up), metal::precise::fmax(held.y, own.most.up)) : held;
        });
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [REDUCTION]

[[kernel]] void chart_series_buckets(device chart_bucket* const buckets [[buffer(0)]],
    const device chart_rows* const series [[buffer(1)]],
    const constant chart_buckets& plan [[buffer(2)]],
    const constant chart_frame& frame [[buffer(3)]],
    const uint2 group [[threadgroup_position_in_grid]]) {
    constexpr uint capacity = 1U << 19U;
    constexpr uint chunks = 1U + (~0U - 1U) / capacity;
    const device chart_rows& own = series[group.y];
    const chart_column across = own.across;
    const chart_column up = own.up;
    const float edge = plan.first + float(group.x);
    const auto starting = [&](const float place) {
        const float value = shading_value_scale_at_coordinate(frame.across, place * plan.size);
        return partition_point(0U, own.count, [&](const uint row) { return graphics::charts::column_value(across, row) < value; });
    };
    const uint start = starting(edge);
    const uint end = starting(edge + 1.0F);
    const uint length = end - start;
    const Worker worker = Worker::active();
    const auto observed = [&](const uint row) {
        const float number = graphics::charts::column_value(up, row);
        return metal::isfinite(number) ? Bucket_sum{float2(number, -number), uint2(row), uint2(row, ~row), float2(number, number * number), 1U} : Bucket_sum::none();
    };
    const Bucket_sum lane = fold(Steps<chunks>(length / capacity + uint(length % capacity != 0U)), Bucket_sum::none(), [&](const uint chunk, const Bucket_sum held) {
        const uint first = chunk * capacity;
        const Bucket_sum part =
            fold_share<capacity>(metal::min(length - first, capacity), worker, Bucket_sum::none(), [&](const uint index, const Bucket_sum sum) { return sum.joined(observed(start + first + index)); });
        return held.joined(part);
    });
    const Bucket_sum whole = lane.reduced();
    const bool filled = whole.present > 0U;
    const auto sampled = [&](const uint row, const uint outside) { return graphics::charts::sample_at(own, filled ? row : length == 0U ? outside : ~0U); };
    const uint before = start > 0U ? start - 1U : ~0U;
    const uint after = end < own.count ? end : ~0U;
    const float count = float(metal::max(whole.present, 1U));
    const chart_bucket bucket{
        group.x == 0U && before != ~0U ? graphics::charts::sample_at(own, before) : sampled(whole.ends.x, before),
        group.x == plan.count - 1U && after != ~0U ? graphics::charts::sample_at(own, after) : sampled(~whole.ends.y, after),
        sampled(whole.rows.x, ~0U),
        sampled(whole.rows.y, ~0U),
        filled ? whole.sums.x / count : NAN,
        filled ? metal::sqrt(whole.sums.y / count) : NAN,
        length,
        whole.present
    };
    metal::simd_is_first() ? void(buckets[size_t(group.y) * plan.count + group.x] = bucket) : void();
}

// --- [LINES]

[[kernel]] void chart_series_lines(device vector_joint* const joints [[buffer(0)]],
    device float* const distances [[buffer(1)]],
    device metal::packed_uint3* const counts [[buffer(2)]],
    device vector_ribbon* const runs [[buffer(3)]],
    device chart_anchor* const anchors [[buffer(4)]],
    const device chart_bucket* const buckets [[buffer(5)]],
    const device chart_anchor* const earlier [[buffer(6)]],
    const device vector_ribbon* const lines [[buffer(7)]],
    const device chart_rows* const series [[buffer(8)]],
    const constant chart_frame& frame [[buffer(9)]],
    const constant chart_buckets& plan [[buffer(10)]],
    const uint line [[threadgroup_position_in_grid]]) {
    constexpr uint most = chart_most_buckets * chart_joints_per_bucket;
    const chart_frame placed = frame;
    const uint length = plan.count * chart_joints_per_bucket;
    const size_t first_joint = size_t(line) * length;
    const device chart_bucket* const own = buckets + size_t(line) * plan.count;
    device vector_ribbon* const drawn = runs + size_t(line) * (plan.count / 2U + 2U);
    device chart_anchor* const own_anchors = anchors + size_t(line) * chart_anchors_per_line;
    const device chart_anchor* const own_earlier = earlier + size_t(line) * chart_anchors_per_line;
    const Worker worker = Worker::active();
    const auto anchor_at = [](const uint number) { return number / chart_buckets_per_anchor % chart_anchors_per_line; };
    const auto sampled = [&](const uint index) {
        const device chart_bucket& bucket = own[index / chart_joints_per_bucket];
        const uint part = index % chart_joints_per_bucket;
        const bool rising = bucket.least.row < bucket.most.row;
        const bool inner = bucket.present > 0U && (part == 1U || part == 2U);
        const chart_sample extreme = (part == 1U) == rising ? bucket.least : bucket.most;
        return inner ? extreme : part == 0U && (bucket.rows > 0U || index == 0U) ? bucket.first : bucket.last;
    };
    const auto point = [&](const uint index) {
        const chart_sample sample = sampled(index);
        return float2(chart_frame_place(placed, sample.across, sample.up));
    };
    const auto held = [&](const uint index) { return index < length && present(point(index)); };
    const auto marked = [&](const uint index) {
        const bool here = held(index);
        const bool joined = here && index > 0U && held(index - 1U);
        const bool same = joined && sampled(index).row == sampled(index - 1U).row;
        return float4(joined ? metal::distance(point(index), point(index - 1U)) : 0.0F, float(here && !same), float(here && !joined), float(here && !held(index + 1U)));
    };
    each_share<chart_anchors_per_line>(chart_anchors_per_line, worker, [&](const uint anchor) { own_anchors[anchor] = {}; });
    metal::simdgroup_barrier(metal::mem_flags::mem_device);
    const float4 total = simd_scan<most>(length, marked, [&](const uint index, const float4 through) {
        const float4 own_marks = marked(index);
        const chart_sample sample = sampled(index);
        const device chart_bucket& bucket = own[index / chart_joints_per_bucket];
        const float rise = bucket.present > 0U ? bucket.most.up - bucket.least.up : 0.0F;
        const packed_float4 values(sample.across, sample.up, float(sample.row), rise);
        const uint joint = uint(through.y) - 1U;
        const auto placed_joint = [&] {
            joints[first_joint + joint] = {packed_float3(point(index), 0.0F), 1.0F, values};
            distances[first_joint + joint] = through.x;
        };
        const auto started = [&] {
            device vector_ribbon& run = drawn[uint(through.z) - 1U];
            const vector_ribbon stated = lines[line];
            run.path = line;
            run.start = {joint, 0.0F, values};
            run.stroke = stated.stroke;
            run.beneath = stated.beneath;
            run.paint = stated.paint;
            run.beneath_paint = stated.beneath_paint;
            run.identity = stated.identity;
            run.lean = stated.lean;
        };
        own_marks.y > 0.0F ? placed_joint() : void();
        own_marks.z > 0.0F ? started() : void();
        own_marks.w > 0.0F ? void(drawn[uint(through.w) - 1U].end = {joint, 0.0F, values}) : void();
        const uint number = plan.number + index / chart_joints_per_bucket;
        const bool anchored = index >= chart_joints_per_bucket && index % chart_joints_per_bucket == 0U && number % chart_buckets_per_anchor == 0U;
        anchored ? void(own_anchors[anchor_at(number)] = {number, plan.size, through.x}) : void();
    });
    metal::simdgroup_barrier(metal::mem_flags::mem_device);
    const uint next = chart_buckets_per_anchor - plan.number % chart_buckets_per_anchor;
    const uint met = metal::simd_min(
        fold_share<chart_anchors_per_line>(metal::subsat(plan.count + chart_buckets_per_anchor - 1U, next) / chart_buckets_per_anchor, worker, ~0U, [&](const uint at, const uint least) {
            const uint place = anchor_at(plan.number + next + at * chart_buckets_per_anchor);
            return own_earlier[place].number == own_anchors[place].number && own_earlier[place].size == own_anchors[place].size && own_anchors[place].size > 0.0F ? metal::min(least, at) : least;
        }));
    const auto moved = [&] {
        constexpr float farthest = 0x1p20F;
        const uint place = anchor_at(plan.number + next + met * chart_buckets_per_anchor);
        return metal::fmod(own_earlier[place].distance - own_anchors[place].distance, farthest);
    };
    const float shift = series[line].anchored != 0U && met != ~0U ? moved() : 0.0F;
    each_share<most>(shift != 0.0F ? uint(total.y) : 0U, worker, [&](const uint joint) { distances[first_joint + joint] += shift; });
    each_share<chart_anchors_per_line>(shift != 0.0F ? chart_anchors_per_line : 0U, worker, [&](const uint anchor) { own_anchors[anchor].distance += shift; });
    const uint parts = uint(total.z);
    each_share<chart_most_buckets / 2U + 2U>(parts, worker, [&](const uint part) {
        device vector_ribbon_end& end = drawn[part].end;
        const uint joint = end.piece;
        const bool alone = joint == drawn[part].start.piece;
        end.piece = alone ? joint : joint - 1U;
        end.share = alone ? 0.0F : 1.0F;
    });
    metal::simd_is_first() ? void(counts[line] = metal::packed_uint3(parts, 1U, 1U)) : void();
}

// --- [BANDS]

[[vertex]] auto chart_band_vertex(const constant chart_band& settings [[buffer(2)]], const uint corner [[vertex_id]]) -> Band_vertex {
    const graphics::charts::Page page(settings.page);
    const chart_frame frame = settings.frame;
    const graphics::charts::Interval whole = graphics::charts::Interval::of(frame, {packed_float2(0.0F, 0.0F), packed_float2(1.0F, 1.0F)}, chart_edge{});
    const float2 at = whole.bounds(quad_corner(corner), 0.0F);
    return {page.at(at), at};
}

[[fragment]] auto chart_band_fragment(
    const Band_vertex input [[stage_in]], const device field_knot* const knots [[buffer(0)]], const device chart_bucket* const buckets [[buffer(1)]], const constant chart_band& settings [[buffer(2)]])
    -> float4 {
    const chart_frame frame = settings.frame;
    const metal::float2x2 moved(metal::dfdx(input.at), metal::dfdy(input.at));
    const float2 shares = graphics::charts::shares_at(frame, input.at);
    const metal::float2x2 change(graphics::charts::shares_beside(frame, shares, input.at + moved[0]) - shares, graphics::charts::shares_beside(frame, shares, input.at + moved[1]) - shares);
    const float2 span(metal::abs(change[0].x) + metal::abs(change[1].x), metal::abs(change[0].y) + metal::abs(change[1].y));
    const float2 across(shading_value_scale_value(frame.across, shares.x - 0.5F * span.x), shading_value_scale_value(frame.across, shares.x + 0.5F * span.x));
    const auto below = [&](const uint series) {
        const float2 reach = graphics::charts::Bucket_line{buckets, settings.buckets, frame.across, series}.reach(across);
        const float2 ends(shading_value_scale_share(frame.up, reach.x), shading_value_scale_share(frame.up, reach.y));
        const float2 widths(span.y, metal::abs(ends.y - ends.x));
        return present(trapezoid_cdf(0.5F * (widths.x + widths.y) + shares.y - 0.5F * (ends.x + ends.y), widths), present(reach));
    };
    const auto level = [&] { return trapezoid_cdf(0.5F * span.y + shares.y - shading_value_scale_share(frame.up, settings.level), float2(span.y, 0.0F)); };
    const float area = metal::abs(below(settings.upper) - (settings.lower == chart_series_none ? level() : below(settings.lower)));
    const Value_colors colors = graphics::charts::channel_colors(settings.color, knots);
    const auto drawn = [&] {
        const float share = shading_value_scale_share_from(colors.scale, frame.up, shares.y);
        const float beside = shading_value_scale_share_from(colors.scale, frame.up, shares.y + span.y);
        return graphics::charts::Page(settings.page).ink(colors.over(share, metal::abs(beside - share))) * (area * settings.opacity);
    };
    return metal::isfinite(area) && area > 0.0F ? drawn() : float4(0.0F);
}
