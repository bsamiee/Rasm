#pragma once

#include "data/parameters/parameter.h"
#include "frame.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/value_scale.h"
#include "graphics/vector/ribbons.h"
#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { chart_most_buckets = 1U << 14U, chart_joints_per_bucket = 4U, chart_buckets_per_anchor = 64U, chart_anchors_per_line = 512U, chart_series_none = 0xFFFFFFFFU };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) chart_series_role : uint32_t {
    chart_series_role_buckets MEANING("A chart_bucket for each bucket, series after series. Bands read it, and bars that show its extremes"),
    chart_series_role_joints MEANING("A vector_joint for each corner of a line, whose values hold the number across, the number up, the row, and the rise within its bucket"),
    chart_series_role_distances MEANING("Page from the start of a line to each joint, without its gaps"),
    chart_series_role_counts MEANING("Three numbers for each line, as the arguments of an indirect draw of its runs"),
    chart_series_role_runs MEANING("A vector_ribbon for each part of a line between two gaps, chart_series_runs of them for each line"),
    chart_series_role_anchors MEANING("Distances along each line kept from picture to picture, so dashes and grain stay on the data while the chart pans"),
    chart_series_role_rows MEANING("A chart_rows for each series"),
    chart_series_role_lines MEANING("A vector_ribbon for each line, with its stroke, paint and identity. Its path and ends are filled in for each run")
} chart_series_role;

typedef struct SUBJECT(form) chart_buckets {
    float size MEANING("Way across that one bucket covers where the scale is straight, a power of 2");
    float first MEANING("Number of the first bucket. Bucket n begins at n times the size, wherever the chart is panned");
    uint32_t count PARAMETER(parameter_unit_one, 1U, chart_most_buckets, "Buckets of each series");
    uint32_t number MEANING("Number of the first bucket counted from value 0, where the chart itself measures from an origin near its window");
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
    chart_channel color MEANING("Straight linear color by the value up under each pixel");
    uint32_t upper MEANING("Series on one side of the band");
    uint32_t lower MEANING("Series on the other side, chart_series_none for a level");
    float level MEANING("Value up the band reaches where no second series bounds it");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Opacity of the band");
} chart_band;

static_assert(sizeof(chart_buckets) == 16U && sizeof(chart_sample) == 12U && sizeof(chart_bucket) == 64U && sizeof(chart_anchor) == 12U);
static_assert(sizeof(chart_band) == 312U && alignof(chart_band) == 8U && __builtin_offsetof(chart_band, color) == 192U && __builtin_offsetof(chart_band, upper) == 296U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

MEANING("Buckets over a frame, none wider than so many units of its page, unless more than the most would be needed. Those that begin beside the frame carry the line in and out. The origin is the "
        "value "
        "its scale across is measured from")
MEMBER(chart_buckets, init(over:page:most:from:)) static inline chart_buckets chart_buckets_over(const chart_frame frame, const float page, const uint32_t most, const double origin) {
    const float beside = 4.0F;
    const float start = shading_value_scale_coordinate(frame.across, frame.across.lowest);
    const float end = shading_value_scale_coordinate(frame.across, frame.across.highest);
    const float low = __builtin_fminf(start, end);
    const float high = __builtin_fmaxf(start, end);
    const float fine = __builtin_floorf(__builtin_log2f((high - low) * page / chart_frame_lengths(frame).x));
    const float coarse = __builtin_ceilf(__builtin_log2f((high - low) / (STATIC_CAST(float, most) - beside)));
    const float size = __builtin_exp2f(__builtin_fmaxf(fine, coarse));
    const float first = __builtin_floorf(low / size) - 1.0F;
    const chart_buckets buckets = {
        size, first, STATIC_CAST(uint32_t, __builtin_floorf(high / size) + 2.0F - first), STATIC_CAST(uint32_t, STATIC_CAST(int64_t, origin / STATIC_CAST(double, size)) + STATIC_CAST(int64_t, first))
    };
    return buckets;
}

MEANING("Most parts gaps cut one line into") PROPERTY(chart_buckets, runs) static inline uint32_t chart_series_runs(const chart_buckets buckets) { return buckets.count / 2U + 2U; }

MEANING("Bytes of a result for so many series") MEMBER(chart_buckets, size(self:count:role:)) static inline size_t chart_series_size(
    const chart_buckets buckets, const uint32_t count, const chart_series_role role) {
    const size_t held = STATIC_CAST(size_t, count) * buckets.count;
    switch (role) {
    case chart_series_role_buckets:
        return held * sizeof(chart_bucket);
    case chart_series_role_joints:
        return held * chart_joints_per_bucket * sizeof(vector_joint);
    case chart_series_role_distances:
        return held * chart_joints_per_bucket * sizeof(float);
    case chart_series_role_counts:
        return STATIC_CAST(size_t, count) * 3U * sizeof(uint32_t);
    case chart_series_role_runs:
        return STATIC_CAST(size_t, count) * chart_series_runs(buckets) * sizeof(vector_ribbon);
    case chart_series_role_anchors:
        return STATIC_CAST(size_t, count) * chart_anchors_per_line * sizeof(chart_anchor);
    case chart_series_role_rows:
        return count * sizeof(chart_rows);
    case chart_series_role_lines:
        return count * sizeof(vector_ribbon);
    }
    return 0U;
}

MEANING("Joints of one line among those of all") MEMBER(chart_buckets, path(self:of:)) static inline vector_ribbon_path chart_series_path(const chart_buckets buckets, const uint32_t line) {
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

// --- [PLANS]

typedef struct chart_series_drawing {
    chart_frame frame;
    chart_buckets buckets;
    uint32_t count MEANING("Series, and lines");
} chart_series_drawing;

static_assert(sizeof(chart_series_drawing) == 120U && alignof(chart_series_drawing) == 4U);

[[gnu::nothrow]]
MEANING("Passes that reduce series to a few samples for each bucket and draw the same pixels as all of them. The columns stay where they are, so the caller keeps their memory on the GPU") size_t
chart_series_plan(const chart_series_drawing* _Nonnull drawing, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Fills a band between a series and another, or a level") RECORD(chart_ink_role) size_t
    chart_band_plan(const chart_band* _Nonnull band, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
