#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/vectors.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { vector_none = ~0U, vector_pixel_steps = 1U << 11U, vector_curve_limit = 1U << 24U, vector_curve_pieces = 1U << 20U, vector_dash_limit = 1U << 16U };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [OUTLINES]

typedef enum __attribute__((enum_extensibility(closed))) vector_verb : uint8_t {
    vector_verb_move MEANING("A point, where a contour starts"),
    vector_verb_line MEANING("A point"),
    vector_verb_quadratic MEANING("A control point and an end"),
    vector_verb_cubic MEANING("Two control points and an end"),
    vector_verb_conic MEANING("A control point and an end, with a weight. The weight cos(a / 2) draws a circular arc of angle a"),
    vector_verb_close MEANING("No point. A stroke joins the end to the start. Fills close every contour")
} vector_verb;

typedef struct vector_path {
    uint32_t verb_count MEANING("Verbs of this path, which follow those of the path before it");
    uint32_t sample_count MEANING("Pen samples of this path, 0 where no hand was recorded");
    uint32_t seed MEANING("Random draws that stay with the path");
    uint32_t revision MEANING("Raised by the caller when the path changes, so an update compares no points");
} vector_path;

typedef struct vector_pen_sample {
    float distance MEANING("Distance along the path, which counts on through its contours");
    float pressure PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Pressure of the hand");
    float altitude PARAMETER(parameter_unit_radian, 0.0F, 1.5707964F, "Angle between the pen and the page, a quarter turn upright");
    float azimuth PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction the pen leans in, on the page");
    float roll PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Turn of the pen about its own length");
    float time PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time since the pen came down");
    packed_float4 values MEANING("Four numbers whose meaning the caller gives");
} vector_pen_sample;

typedef struct vector_curve {
    packed_float2 start;
    packed_float2 start_control;
    packed_float2 end_control;
    packed_float2 end;
    float weight MEANING("Weight of both control points against the ends, 1 for a polynomial");
} vector_curve;

typedef struct vector_contour {
    uint32_t first_curve;
    uint32_t curve_count;
    uint32_t closed;
} vector_contour;

typedef struct vector_span {
    float distance MEANING("Length of the contour before this curve");
    float whole MEANING("Length of the contour");
    uint32_t contour;
    uint32_t previous MEANING("Curve of some length before this one along the contour, vector_none where there is none");
    uint32_t next MEANING("Curve of some length after this one along the contour, vector_none where there is none");
} vector_span;

typedef struct vector_arc {
    packed_float2 start;
    packed_float2 control;
    packed_float2 end;
    uint32_t placed MEANING("Placed shape it belongs to");
} vector_arc;

typedef struct vector_piece {
    uint32_t placed;
    uint32_t curve;
    uint32_t dash MEANING("Number of the dash along its contour, 0 for a fill or a solid stroke");
    float start MEANING("Distance along the contour, minus infinity where the line runs on over the seam of a closed path");
    float end MEANING("Distance along the contour, infinity where the line runs on over the seam");
} vector_piece;

// --- [STROKES]

typedef enum __attribute__((enum_extensibility(closed))) vector_cap : uint16_t { vector_cap_butt, vector_cap_square, vector_cap_round, vector_cap_brushed } vector_cap;

typedef enum __attribute__((enum_extensibility(closed))) vector_join : uint16_t { vector_join_miter, vector_join_round, vector_join_bevel } vector_join;

typedef enum __attribute__((enum_extensibility(closed))) vector_width_space : uint16_t { vector_width_space_path, vector_width_space_pixels } vector_width_space;

typedef struct vector_width {
    float position MEANING("Share of the contour's length");
    float left PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Half width on the left, 1 at the stroke's own width");
    float right PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Half width on the right, 1 at the stroke's own width");
} vector_width;

typedef struct vector_stroke {
    float width MEANING("Lengths of a stroke are units of the path or pixels, as its space says");
    float offset MEANING("Distance of the stroke's middle from the path, positive on its left");
    float miter_limit PARAMETER(parameter_unit_one, 1.0F, 1000.0F, "Longest miter as a multiple of the width, a bevel beyond it");
    float start_taper MEANING("Length over which the width grows from 0 at the start");
    float end_taper MEANING("Length over which the width falls to 0 at the end");
    float bristle_width MEANING("Width of one bristle of a brushed cap");
    float bristle_length MEANING("Longest reach of a bristle past the end");
    float dash_phase MEANING("Length into the pattern at which the path starts");
    uint32_t first_dash;
    uint32_t dash_count MEANING("Lengths drawn and left out in turn, at most vector_dash_limit, 0 for a solid stroke");
    uint32_t first_width;
    uint32_t width_count MEANING("Entries of the width profile, ascending in position, 0 for an even width");
    vector_cap start_cap;
    vector_cap end_cap;
    vector_join join;
    vector_width_space space;
} vector_stroke;

static_assert(sizeof(vector_verb) == 1U && sizeof(vector_path) == 16U && alignof(vector_path) == 4U);
static_assert(sizeof(vector_pen_sample) == 40U && alignof(vector_pen_sample) == 4U && __builtin_offsetof(vector_pen_sample, values) == 24U);
static_assert(sizeof(vector_curve) == 36U && alignof(vector_curve) == 4U);
static_assert(sizeof(vector_contour) == 12U && alignof(vector_contour) == 4U);
static_assert(sizeof(vector_span) == 20U && alignof(vector_span) == 4U);
static_assert(sizeof(vector_piece) == 20U && alignof(vector_piece) == 4U);
static_assert(sizeof(vector_arc) == 28U && alignof(vector_arc) == 4U);
static_assert(sizeof(vector_width) == 12U && alignof(vector_width) == 4U);
static_assert(sizeof(vector_stroke) == 56U && alignof(vector_stroke) == 4U);
static_assert(__builtin_offsetof(vector_stroke, first_dash) == 32U && __builtin_offsetof(vector_stroke, start_cap) == 48U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline float vector_stroke_reach(const vector_stroke stroke) {
    const float square = 1.41421356F;
    const float corner = stroke.join == vector_join_miter && stroke.miter_limit > square ? stroke.miter_limit : square;
    return ((stroke.offset < 0.0F ? -stroke.offset : stroke.offset) + 0.5F * stroke.width) * corner + stroke.bristle_length;
}

static inline bool vector_stroke_measured(const vector_stroke stroke) { return stroke.dash_count != 0U || stroke.width_count != 0U || stroke.start_taper > 0.0F || stroke.end_taper > 0.0F; }

#ifndef __METAL_VERSION__

// --- [CURVES]

static inline vector_curve vector_cubic(const simd_float2 start, const simd_float2 start_control, const simd_float2 end_control, const simd_float2 end) {
    const vector_curve curve = {{start.x, start.y}, {start_control.x, start_control.y}, {end_control.x, end_control.y}, {end.x, end.y}, 1.0F};
    return curve;
}

static inline vector_curve vector_quadratic(const simd_float2 start, const simd_float2 control, const simd_float2 end) {
    return vector_cubic(start, start + (control - start) * (2.0F / 3.0F), end + (control - end) * (2.0F / 3.0F), end);
}

static inline vector_curve vector_conic(const simd_float2 start, const simd_float2 control, const simd_float2 end, const float weight) {
    const float share = 1.0F / (1.0F + 2.0F * weight);
    vector_curve curve = vector_cubic(start, share * start + (2.0F * weight * share) * control, share * end + (2.0F * weight * share) * control, end);
    curve.weight = (1.0F + 2.0F * weight) / 3.0F;
    return curve;
}

static inline vector_curve vector_line(const simd_float2 start, const simd_float2 end) { return vector_cubic(start, start + (end - start) / 3.0F, end + (start - end) / 3.0F, end); }

// --- [PATHS]

typedef struct vector_paths {
    const vector_path* _Nullable paths;
    size_t path_count;
    const vector_verb* _Nullable verbs;
    size_t verb_count;
    const packed_float2* _Nullable points;
    size_t point_count;
    const float* _Nullable weights MEANING("One for each conic");
    size_t weight_count;
    const vector_pen_sample* _Nullable samples;
    size_t sample_count;
} vector_paths;

typedef struct vector_outline {
    uint32_t curve_count;
    uint32_t contour_count;
} vector_outline;

#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] MEANING("Turns verbs into curves joined end to end and the contours they form, and returns how many of each there are. Null arrays only count. contours_before has a place for "
                         "each path and one more, and receives the contours of all paths before it. No path at all comes back where the verbs do not take exactly the points and weights given, "
                         "one draws before its path has moved, or a weight is not a finite number above 0") vector_outline
    vector_paths_outline(vector_paths paths, vector_curve* _Nullable curves, vector_contour* _Nullable contours, uint32_t* _Nullable contours_before);

// --- [LENGTHS]

[[gnu::nothrow]] MEANING("Fills a span for each curve of the contours from the first one named, lengths in the units the transform leads to. Spans start at the first curve of that "
                         "contour") void vector_paths_measure(const vector_curve* _Nullable curves,
    uint32_t curve_count,
    const vector_contour* _Nullable contours,
    uint32_t contour_count,
    uint32_t first_contour,
    simd_float3x3 transform,
    vector_span* _Nullable spans);

#ifdef __cplusplus
}
#endif

typedef enum __attribute__((enum_extensibility(closed))) vector_length_unit : uint8_t {
    vector_length_unit_pixels,
    vector_length_unit_viewport_width,
    vector_length_unit_viewport_height,
    vector_length_unit_viewport_short_side,
    vector_length_unit_viewport_long_side
} vector_length_unit;

static inline float vector_length_in_pixels(const float length, const vector_length_unit unit, const simd_uint2 viewport) {
    const simd_float2 extent = simd_float(viewport);
    const simd_float4 sides = {extent.x, extent.y, simd_reduce_min(extent), simd_reduce_max(extent)};
    return unit == vector_length_unit_pixels ? length : length * sides[unit - vector_length_unit_viewport_width];
}

#endif
