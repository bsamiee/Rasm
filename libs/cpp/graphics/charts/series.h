#pragma once

#include "data/parameters/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/value_scale.h"
#include "graphics/vector/ribbons.h"

#include "frame.h"

#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { chart_most_buckets = 1U << 14U, chart_joints_per_bucket = 4U, chart_buckets_per_anchor = 64U, chart_anchors_per_line = 512U, chart_series_none = 0xFFFFFFFFU };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) chart_series_role : uint32_t {
    chart_series_role_buckets MEANING("A chart_bucket for each bucket, series after series"),
    chart_series_role_joints MEANING("A vector_joint for each corner of a line, whose values hold the number across, the number up, the row, and the rise within its bucket"),
    chart_series_role_distances MEANING("Page from the start of a line to each joint, without its gaps"),
    chart_series_role_counts MEANING("Three numbers for each line, as the arguments of an indirect draw of its runs"),
    chart_series_role_runs MEANING("A vector_ribbon for each part of a line between two gaps. Each line has room for chart_series_runs of them, or for half its sample slots"),
    chart_series_role_anchors MEANING("Distances along each line kept from picture to picture, so dashes and grain stay on the data while the chart pans"),
    chart_series_role_rows MEANING("A chart_rows for each series"),
    chart_series_role_lines MEANING("A vector_ribbon for each line, with its stroke, paint and identity. Its path and ends are filled in for each run"),
    chart_series_role_paths MEANING("A vector_ribbon_path for each line, with its first joint and as many as were written"),
    chart_series_role_offsets MEANING("First sample slot of each line, then their total. A line takes its rows rounded up to an even number, at least 2"),
    chart_series_role_waveform MEANING("A chart_bucket for each bucket whose mean square root is of the sound itself, less the size of the origin its values are measured from. up_end holds the same "
                                       "samples measured from 0. Made alone")
} chart_series_role;

typedef struct SUBJECT(form) chart_buckets {
    float size MEANING("Way across that one bucket covers where the scale is straight, a power of 2");
    float first MEANING("Number of the first bucket. Bucket n begins at n times the size, wherever the chart is panned");
    uint32_t count PARAMETER(parameter_unit_one, 1U, chart_most_buckets, "Buckets of each series");
    uint32_t number MEANING("Number of the first bucket counted from value 0, where the chart itself measures from an origin near its window");
    uint32_t samples
        MEANING("Sample slots of all lines, which keep every row. 0 reduces each bucket to four samples, for a waveform or lines without a gap whose places across all rise or are all one");
} chart_buckets;

typedef struct chart_sample {
    float across;
    float up;
    uint32_t row;
} chart_sample;

typedef struct chart_bucket {
    chart_sample first MEANING("Sample the line enters by. An empty bucket holds the sample before it");
    chart_sample last MEANING("Sample the line leaves by. An empty bucket holds the sample after it");
    chart_sample least;
    chart_sample most;
    float mean;
    float root_mean_square;
    uint32_t rows;
    uint32_t present MEANING("Rows that hold a number");
} chart_bucket;

typedef struct chart_anchor {
    uint32_t number MEANING("Bucket it stands at, as chart_buckets counts them");
    float size MEANING("Size of that bucket. 0 for none");
    float distance MEANING("Page from the start of the line to it");
} chart_anchor;

typedef struct SUBJECT(form) chart_band {
    chart_frame frame;
    chart_page page;
    chart_buckets buckets;
    uint32_t monotone MEANING("1 where each line of the band runs one way across the page, even over its gaps. Lines reduced to buckets always do");
    chart_channel color MEANING("Straight linear color by the value up under each pixel");
    uint32_t upper MEANING("Series on one side of the band");
    uint32_t lower MEANING("Series on the other side, chart_series_none for a level");
    float level MEANING("Value up the band reaches where no second series bounds it");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Opacity of the band");
} chart_band;

static_assert(sizeof(chart_buckets) == 20U && alignof(chart_buckets) == 4U && __builtin_offsetof(chart_buckets, number) == 12U && __builtin_offsetof(chart_buckets, samples) == 16U);
static_assert(sizeof(chart_sample) == 12U && __builtin_offsetof(chart_sample, row) == 8U && sizeof(chart_bucket) == 64U && sizeof(chart_anchor) == 12U);
static_assert(sizeof(chart_band) == 320U && alignof(chart_band) == 8U && __builtin_offsetof(chart_band, monotone) == 196U && __builtin_offsetof(chart_band, color) == 200U
              && __builtin_offsetof(chart_band, upper) == 304U);

#ifndef __METAL_VERSION__

typedef struct chart_series_drawing {
    chart_frame frame;
    chart_buckets buckets;
    uint32_t count MEANING("Series, and lines");
} chart_series_drawing;

static_assert(sizeof(chart_series_drawing) == 124U && alignof(chart_series_drawing) == 4U && __builtin_offsetof(chart_series_drawing, count) == 120U);

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Most parts gaps cut one line into where each bucket keeps four samples") PROPERTY(chart_buckets, runs) static inline uint32_t chart_series_runs(const chart_buckets buckets) {
    return buckets.count / 2U + 2U;
}

#ifndef __METAL_VERSION__

MEANING("Buckets over a frame, none wider than so many units of its page, unless more than the most would be needed. Those that begin beside the frame carry the line in and out. The origin is the "
        "value its scale across is measured from. The count is 0 where the scale, the width or the most allow none")
MEMBER(chart_buckets, init(over:page:most:from:)) static inline chart_buckets chart_buckets_over(const chart_frame frame, const float page, const uint32_t most, const double origin) {
    const float limit = 16777216.0F;
    const float start = shading_value_scale_coordinate(frame.across, frame.across.lowest);
    const float end = shading_value_scale_coordinate(frame.across, frame.across.highest);
    const float low = __builtin_fminf(start, end);
    const float high = __builtin_fmaxf(start, end);
    const float span = high - low;
    const float length = chart_frame_lengths(frame).x;
    const float farthest = __builtin_fmaxf(__builtin_fabsf(low), __builtin_fabsf(high));
    const float held = farthest > 0.0F ? __builtin_floorf(__builtin_log2f(farthest)) : 0.0F;
    const bool stated = most > 4U && most <= chart_most_buckets && __builtin_isfinite(start) && __builtin_isfinite(end) && __builtin_isfinite(span) && page > 0.0F && page <= __FLT_MAX__
                        && length > 0.0F && length <= __FLT_MAX__;
    const bool spread = stated && span > 0.0F;
    const float fine = spread ? __builtin_floorf(__builtin_log2f(span) + __builtin_log2f(page) - __builtin_log2f(length)) : held;
    const float coarse = spread ? __builtin_ceilf(__builtin_log2f(span / STATIC_CAST(float, most - 4U))) : held;
    const float least = __builtin_fmaxf(__builtin_fmaxf(fine, coarse), held - 23.0F);
    const float base = __builtin_exp2f(__builtin_fminf(__builtin_fmaxf(least, -126.0F), 127.0F));
    const float size = farthest / base < limit - 2.0F ? base : 2.0F * base;
    const float first = __builtin_floorf(low / size) - 1.0F;
    const float count = __builtin_floorf(high / size) + 2.0F - first;
    const double period = 4294967296.0 * STATIC_CAST(double, size);
    const double rest = __builtin_remainder(origin, period);
    const double shifted = origin > 0.0 && rest < 0.0 ? rest + period : origin < 0.0 && rest > 0.0 ? rest - period : rest;
    const bool planned = stated && size <= __FLT_MAX__ && count >= 3.0F && count <= STATIC_CAST(float, most) && -period <= rest && rest <= period;
    const uint32_t number = planned ? STATIC_CAST(uint32_t, STATIC_CAST(int64_t, shifted / STATIC_CAST(double, size)) + STATIC_CAST(int64_t, first)) : 0U;
    const chart_buckets buckets = {size, first, planned ? STATIC_CAST(uint32_t, count) : 0U, number, 0U};
    return buckets;
}

MEANING("Bytes of a result for so many series, 0 for one these buckets have no room or use for") MEMBER(chart_buckets, size(self:count:role:)) static inline size_t chart_series_size(
    const chart_buckets buckets, const uint32_t count, const chart_series_role role) {
    const bool kept = buckets.samples > 0U;
    const bool planned = count > 0U && count <= UINT16_MAX && buckets.count > 0U && buckets.count <= chart_most_buckets
                         && (!kept || (buckets.samples % 2U == 0U && buckets.samples / 2U >= count && role != chart_series_role_waveform));
    const size_t lines = planned ? count : 0U;
    const size_t held = lines * buckets.count;
    const size_t joints = !kept ? held * chart_joints_per_bucket : planned ? buckets.samples : 0U;
    switch (role) {
    case chart_series_role_buckets:
    case chart_series_role_waveform:
        return held * sizeof(chart_bucket);
    case chart_series_role_joints:
        return joints * sizeof(vector_joint);
    case chart_series_role_distances:
        return joints * sizeof(float);
    case chart_series_role_counts:
        return lines * 3U * sizeof(uint32_t);
    case chart_series_role_runs:
        return (kept ? joints / 2U : lines * chart_series_runs(buckets)) * sizeof(vector_ribbon);
    case chart_series_role_anchors:
        return lines * chart_anchors_per_line * sizeof(chart_anchor);
    case chart_series_role_rows:
        return lines * sizeof(chart_rows);
    case chart_series_role_lines:
        return lines * sizeof(vector_ribbon);
    case chart_series_role_paths:
        return lines * sizeof(vector_ribbon_path);
    case chart_series_role_offsets:
        return kept && planned ? (lines + 1U) * sizeof(uint32_t) : 0U;
    }
    return 0U;
}

MEANING("Room for the joints of one line where each bucket keeps four samples") MEMBER(chart_buckets, pathCapacity(self:of:)) static inline vector_ribbon_path chart_series_path_capacity(
    const chart_buckets buckets, const uint32_t line) {
    const uint32_t joints = buckets.count * chart_joints_per_bucket;
    const vector_ribbon_path path = {line * joints, joints, 0U};
    return path;
}

MEANING("Eye that sees lines where the page lies, for vector_ribbon_slot_view") MEMBER(chart_page, view(self:nearest:)) static inline vector_ribbon_view chart_page_view(
    const chart_page page, const float nearest) {
    const float right = __builtin_hypotf(page.extent.x * page.clip.rows[0].x, page.extent.y * page.clip.rows[0].y);
    const float down = __builtin_hypotf(page.extent.x * page.clip.rows[1].x, page.extent.y * page.clip.rows[1].y);
    const vector_ribbon_view view = {page.clip, page.extent, 0.5F * __builtin_fmaxf(right, down), nearest, 0U};
    return view;
}

[[gnu::nothrow]] MEANING("Passes that reduce series to buckets and draw lines through their rows in order, with the same pixels as all of them. The columns stay where they are, so the caller keeps "
                         "their memory on the GPU") size_t
chart_series_plan(const chart_series_drawing* _Nonnull drawing, SCHEDULING_OUTPUT);

[[gnu::nothrow]] MEANING("Fills a band between a series and another, or a level") RECORD(chart_ink_role) size_t chart_band_plan(const chart_band* _Nonnull band, SCHEDULING_OUTPUT);

#ifdef __cplusplus
}
#endif
#endif
