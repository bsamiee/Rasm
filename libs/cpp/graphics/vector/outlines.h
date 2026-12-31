#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) vector_fill_rule : uint16_t {
    vector_fill_rule_nonzero,
    vector_fill_rule_even_odd,
    vector_fill_rule_nonoverlapping MEANING("The outlines never overlap, so coverage is the winding itself and no sample is taken")
} vector_fill_rule;

typedef enum __attribute__((enum_extensibility(closed))) vector_cap : uint32_t { vector_cap_butt, vector_cap_square, vector_cap_round, vector_cap_brushed } vector_cap;

typedef enum __attribute__((enum_extensibility(closed))) vector_join : uint16_t { vector_join_miter, vector_join_round, vector_join_bevel } vector_join;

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
    uint32_t seed MEANING("Random draws that stay with the path. 0 for those of the place it starts at");
} vector_path;

typedef struct SUBJECT(form) vector_pen_sample {
    packed_float2 place MEANING("Where the pen was, in units of the path");
    float distance MEANING("Distance along the path, which counts on through its contours");
    float pressure PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Pressure of the hand");
    float altitude PARAMETER(parameter_unit_radian, 0.0F, 1.5707964F, "Angle between the pen and the page, a quarter turn upright");
    float azimuth PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction the pen leans in, on the page");
    float roll PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Turn of the pen about its own length");
    float time PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time since the pen came down");
    packed_float4 values MEANING("Four numbers whose meaning the caller gives");
} vector_pen_sample;

static_assert(sizeof(vector_verb) == 1U && sizeof(vector_path) == 12U && alignof(vector_path) == 4U);
static_assert(sizeof(vector_pen_sample) == 48U && alignof(vector_pen_sample) == 4U && __builtin_offsetof(vector_pen_sample, values) == 32U);

#ifndef __METAL_VERSION__

typedef struct vector_paths {
    const vector_path* _Nullable COUNTED_BY(path_count) paths;
    size_t path_count;
    const vector_verb* _Nullable COUNTED_BY(verb_count) verbs;
    size_t verb_count;
    const packed_float2* _Nullable COUNTED_BY(point_count) points;
    size_t point_count;
    const float* _Nullable COUNTED_BY(weight_count) weights MEANING("One for each conic");
    size_t weight_count;
    const vector_pen_sample* _Nullable COUNTED_BY(sample_count) samples;
    size_t sample_count;
} vector_paths;

#endif
