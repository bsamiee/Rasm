#pragma once

#include "frame.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/value_scale.h"
#include "graphics/vector/ribbons.h"
#ifndef __METAL_VERSION__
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
    chart_series_role_anchors MEANING("Distances along each line kept from picture to picture, so dashes and grain stay on the data while the chart pans")
} chart_series_role;

typedef struct chart_series {
    chart_column across MEANING("Rises from row to row. The number of the row for even samples");
    chart_column up MEANING("A missing number leaves a gap");
    uint32_t rows;
    uint32_t anchored PARAMETER(parameter_unit_one, 0U, 1U, "1 measures its line on from the picture before, 0 from where it enters the page, as a taper needs");
} chart_series;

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
    metal_table_texture ranks MEANING("Values in rising order, for a ranked scale");
    field_response colors MEANING("Straight linear color at each share of the scale, by the value up under each pixel");
    value_scale scale;
    uint32_t upper MEANING("Series on one side of the band");
    uint32_t lower MEANING("Series on the other side, chart_series_none for a level");
    float level MEANING("Value up the band reaches where no second series bounds it");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Opacity of the band");
    uint32_t reserved;
} chart_band;

static_assert(sizeof(chart_series) == 104U && alignof(chart_series) == 8U);
static_assert(sizeof(chart_buckets) == 16U && sizeof(chart_sample) == 12U && sizeof(chart_bucket) == 64U && sizeof(chart_anchor) == 12U);
static_assert(sizeof(chart_band) == 280U && alignof(chart_band) == 8U && __builtin_offsetof(chart_band, ranks) == 192U && __builtin_offsetof(chart_band, upper) == 260U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wold-style-cast"

MEANING("Buckets over a frame, none wider than so many units of its page, unless more than the most would be needed. Those that begin beside the frame carry the line in and out. The origin is the "
        "value "
        "its scale across is measured from") static inline chart_buckets chart_buckets_over(const chart_frame frame, const float page, const uint32_t most, const double origin) {
    const float beside = 4.0F;
    const float start = value_scale_coordinate(frame.across, frame.across.lowest);
    const float end = value_scale_coordinate(frame.across, frame.across.highest);
    const float low = __builtin_fminf(start, end);
    const float high = __builtin_fmaxf(start, end);
    const float fine = __builtin_floorf(__builtin_log2f((high - low) * page / chart_frame_lengths(frame).x));
    const float coarse = __builtin_ceilf(__builtin_log2f((high - low) / ((float)most - beside)));
    const float size = __builtin_exp2f(__builtin_fmaxf(fine, coarse));
    const float first = __builtin_floorf(low / size) - 1.0F;
    const chart_buckets buckets = {size, first, (uint32_t)(__builtin_floorf(high / size) + 2.0F - first), (uint32_t)((int64_t)(origin / (double)size) + (int64_t)first)};
    return buckets;
}

#pragma clang diagnostic pop

MEANING("Most parts gaps cut one line into") static inline uint32_t chart_series_runs(const chart_buckets buckets) { return buckets.count / 2U + 2U; }

MEANING("Joints of one line among those of all") static inline vector_ribbon_path chart_series_path(const chart_buckets buckets, const uint32_t line) {
    const uint32_t joints = buckets.count * chart_joints_per_bucket;
    const vector_ribbon_path path = {line * joints, joints, 0U};
    return path;
}

MEANING("Eye that sees lines where the page lies, for vector_ribbon_slot_view") static inline vector_ribbon_view chart_page_view(const chart_page page, const float nearest) {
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
    const chart_series* _Nullable series;
    const vector_ribbon* _Nullable lines MEANING("Stroke, paint and identity of each line. Its path and ends are filled in for each run");
} chart_series_drawing;

static_assert(sizeof(chart_series_drawing) == 136U && alignof(chart_series_drawing) == 8U);

[[gnu::nothrow]]
MEANING("Passes that reduce series to a few samples for each bucket and draw the same pixels as all of them. The columns stay where they are, so the caller keeps their memory on the GPU") size_t
chart_series_plan(const chart_series_drawing* _Nonnull drawing, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
