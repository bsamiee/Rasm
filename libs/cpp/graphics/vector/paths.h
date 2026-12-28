#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifndef __METAL_VERSION__
#include <simd/common.h>
#include <simd/conversion.h>
#include <simd/matrix_types.h>
#include <simd/types.h>
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { vector_none = ~0U, vector_pixel_steps = 1U << 11U, vector_curve_limit = 1U << 24U, vector_curve_pieces = 1U << 20U, vector_dash_limit = 1U << 16U };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [OUTLINES]

typedef struct vector_curve {
    packed_float2 start;
    packed_float2 start_control;
    packed_float2 end_control;
    packed_float2 end;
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
    uint32_t shape;
} vector_arc;

typedef struct vector_piece {
    uint32_t shape;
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

static_assert(sizeof(vector_curve) == 32U && alignof(vector_curve) == 4U);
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
    const vector_curve curve = {{start.x, start.y}, {start_control.x, start_control.y}, {end_control.x, end_control.y}, {end.x, end.y}};
    return curve;
}

static inline vector_curve vector_quadratic(const simd_float2 start, const simd_float2 control, const simd_float2 end) {
    return vector_cubic(start, start + (control - start) * (2.0F / 3.0F), end + (control - end) * (2.0F / 3.0F), end);
}

static inline vector_curve vector_line(const simd_float2 start, const simd_float2 end) { return vector_cubic(start, start + (end - start) / 3.0F, end + (start - end) / 3.0F, end); }

// --- [LENGTHS]

#ifdef __cplusplus
extern "C" {
#endif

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
