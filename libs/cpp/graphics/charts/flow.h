#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/primitives.h"

#include "frame.h"

#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#include "graphics/vector/paints.h"
#include "graphics/vector/ribbons.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { chart_flow_most_steps = 32U, chart_flow_tile = 256U, chart_trail_most_stations = 64U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) chart_flow_role : uint32_t {
    chart_flow_role_vectors MEANING("Vector of the field at each texel in x and y. Not a number where nothing was measured"),
    chart_flow_role_noise MEANING("Tile the streaks are drawn from, which stays as long as their seed does"),
    chart_flow_role_arrows MEANING("A chart_arrow for each place, row after row, as many as chart_flow_arrows_over gives for the page"),
    chart_flow_role_streaks MEANING("Length of the vector in x, how much of a pixel was measured in y, and the tone of its streak in z"),
    chart_flow_role_joints
    MEANING("A vector_joint for each station of each trail, from its tail to its head, as many trails as arrows. Its values hold the texel, the length of the vector and the seconds behind the head"),
    chart_flow_role_distances MEANING("Page from the tail of a trail to each of its stations"),
    chart_flow_role_paths MEANING("A vector_ribbon_path for each trail"),
    chart_flow_role_trails MEANING("A vector_ribbon for each trail, all by the first stroke"),
    chart_flow_role_paints MEANING("A vector_paint for each trail, by the length of the vector at its head"),
    chart_flow_role_density MEANING("Picture over the texels of the field, whose red where a trail starts is a factor on the density"),
    chart_flow_role_thickness MEANING("Picture as that of the density, a factor on the thickness"),
    chart_flow_role_strength MEANING("Picture as that of the density, a factor on the strength"),
    chart_flow_role_knots MEANING("The field_knot rows of the colors of the trails")
} chart_flow_role;

typedef enum __attribute__((enum_extensibility(closed))) chart_direction : uint32_t {
    chart_direction_vector,
    chart_direction_axis MEANING("A vector and its opposite mean the same, as in the grain of wood or a stress")
} chart_direction;

typedef struct SUBJECT(form) chart_flow {
    packed_float2 corner MEANING("Texel of the field at the top left of the page");
    packed_float2 step MEANING("Texels of the field from one pixel of the page to the next");
    packed_float2 axes
        MEANING("Way right on the page for a vector of 1 in x, and down for one of 1 in y. Only their sides and their proportion count, so wind stated northward takes a second one below 0");
    float reference PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Length of a strong vector. Weaker ones give way to it where two texels meet");
    float length PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Way a streak runs to each side") USUAL(4.0F, 64.0F);
    float grain PARAMETER(parameter_unit_pixel, 0.5F, __FLT_MAX__, "Width of a streak") USUAL(1.0F, 4.0F);
    float contrast PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Difference between dark and light streaks") USUAL(0.5F, 3.0F);
    float phase PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Ripples that have passed along each streak");
    float ripple PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength of the ripple that shows which way a streak runs") USUAL(0.0F, 0.6F);
    float spacing PARAMETER(parameter_unit_pixel, 1.0F, __FLT_MAX__, "Way from one arrow to the next. It moves by powers of 2 of the field, so arrows stay on it while the page pans")
        USUAL(12.0F, 48.0F);
    uint32_t steps PARAMETER(parameter_unit_one, 1U, chart_flow_most_steps, "Steps to each side") USUAL(8U, 24U);
    uint32_t columns MEANING("Arrows in a row, by chart_flow_arrows_over. The plan works it out");
    chart_direction direction;
    uint32_t seed SEED("Draw of the streaks");
    uint32_t reserved;
} chart_flow;

typedef struct SUBJECT(motion) chart_trails {
    packed_float2 life PARAMETER(parameter_unit_second, 0x1p-10F, __FLT_MAX__, "Shortest and longest time a trail lasts before another starts near its place") USUAL(1.0F, 8.0F);
    float tail PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time of its way that a trail shows behind its head") USUAL(0.2F, 3.0F);
    float pace PARAMETER(parameter_unit_pixel, -INFINITY, INFINITY, "Page a vector of length 1 crosses in a second. Below 0 it runs back");
    float time PARAMETER(parameter_unit_second, -__FLT_MAX__, __FLT_MAX__, "Moment that is drawn. Trails depend on it alone, so a clip can be drawn in any order");
    uint32_t stations PARAMETER(parameter_unit_one, 0U, chart_trail_most_stations, "Points each trail is drawn through. Zero and one both draw a two-point path") USUAL(8U, 32U);
    float density PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the places that hold a trail, drawn anew for each life");
    float thickness PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Factor on the width of the stroke") USUAL(0.5F, 2.0F);
    float strength PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Factor on the opacity of a trail up to 1, and on its light past that") USUAL(0.0F, 4.0F);
    float fading PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Exponent of the share of its life a trail has left, which its opacity falls by. 0 for none") USUAL(0.0F, 2.0F);
    chart_channel color MEANING("Straight linear color by the length of the vector at the head");
    shading_color_encoding encoding MEANING("Encoding of the target");
} chart_trails;

typedef struct SUBJECT(form) chart_arrow {
    packed_float2 at MEANING("Page point");
    float turn PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Heading from the top of the page toward its right, not a number where nothing was measured") USUAL(-3.1415927F, 3.1415927F);
    float length MEANING("Mean length of the vectors around the arrow");
} chart_arrow;

static_assert(sizeof(chart_flow) == 72U && alignof(chart_flow) == 4U);
static_assert(sizeof(chart_trails) == 152U && alignof(chart_trails) == 8U && __builtin_offsetof(chart_trails, color) == 40U);
static_assert(sizeof(chart_arrow) == 16U && alignof(chart_arrow) == 4U);

#ifndef __METAL_VERSION__

typedef struct chart_flow_drawing {
    chart_flow flow;
    uint32_t width MEANING("Texels of the field");
    uint32_t height;
    chart_trails trails MEANING("Read where trails are asked for");
} chart_flow_drawing;

static_assert(sizeof(chart_flow_drawing) == 232U && alignof(chart_flow_drawing) == 8U);

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Texels from one arrow to the next along one axis, 0 where the step or the spacing gives none") MEMBER(chart_flow, pitch(spacing:step:)) static inline float chart_flow_pitch(
    const float spacing, const float step) {
#ifdef __METAL_VERSION__
#pragma METAL fp math_mode(safe)
#endif
    const float distance = spacing * SCALAR(fabs)(step);
    const float pitch = SCALAR(exp2)(SCALAR(floor)(SCALAR(log2)(distance) + 0.5F));
    return distance >= __FLT_MIN__ && pitch <= __FLT_MAX__ ? pitch : 0.0F;
}

MEANING("Arrows that cover a length of the page along one axis, 0 where there are none, or more than whole texels can number")
MEMBER(chart_flow, count(corner:step:spacing:length:)) static inline float
chart_flow_count(const float corner, const float step, const float spacing, const float length) {
#ifdef __METAL_VERSION__
#pragma METAL fp math_mode(safe)
#endif
    const float limit = 2147483648.0F;
    const float pitch = chart_flow_pitch(spacing, step);
    const float intervals = pitch > 0.0F ? SCALAR(ceil)(length * (SCALAR(fabs)(step) / pitch)) : 0.0F;
    const float first = pitch > 0.0F ? SCALAR(floor)(corner / pitch) : 0.0F;
    const float last = step < 0.0F ? first - intervals : first + intervals;
    const float low = SCALAR(fmin)(first, last);
    const float high = SCALAR(fmax)(first, last);
    const float radius = 0.5F * SCALAR(fmax)(pitch, 1.0F);
    const float room = step < 0.0F ? limit + first : limit - first;
    const bool planned = intervals > 0.0F && intervals < 16777216.0F && (intervals < room || (step < 0.0F && intervals <= room)) && low >= -limit && high < limit
                         && (low + 0.5F) * pitch - radius >= -limit && (high + 0.5F) * pitch + radius < limit;
    return planned ? intervals + 1.0F : 0.0F;
}

MEANING("Columns and rows of arrows that cover a page, both 0 where either axis has none") MEMBER(chart_flow, arrows(self:width:height:)) static inline packed_float2 chart_flow_arrows_over(
    const chart_flow flow, const float width, const float height) {
    const float columns = chart_flow_count(flow.corner.x, flow.step.x, flow.spacing, width);
    const float rows = chart_flow_count(flow.corner.y, flow.step.y, flow.spacing, height);
    const bool planned = columns > 0.0F && rows > 0.0F && STATIC_CAST(uint32_t, columns) <= 0xFFFFFFFFU / STATIC_CAST(uint32_t, rows);
    const packed_float2 arrows = {planned ? columns : 0.0F, planned ? rows : 0.0F};
    return arrows;
}

#ifndef __METAL_VERSION__

MEANING("Bytes of a buffer the plan fills for a page, 0 for a picture and for trails or arrows it refuses")
MEMBER(chart_flow_drawing, size(self:width:height:of:)) static inline size_t chart_flow_size(const chart_flow_drawing drawing, const float width, const float height, const chart_flow_role role) {
    const packed_float2 arrows = chart_flow_arrows_over(drawing.flow, width, height);
    const size_t count = STATIC_CAST(size_t, arrows.x) * STATIC_CAST(size_t, arrows.y);
    const size_t stations = drawing.trails.stations > 2U ? drawing.trails.stations : 2U;
    const size_t places = stations <= chart_trail_most_stations && count <= UINT32_MAX / stations ? count : 0U;
    switch (role) {
    case chart_flow_role_arrows:
        return count * sizeof(chart_arrow);
    case chart_flow_role_joints:
        return places * stations * sizeof(vector_joint);
    case chart_flow_role_distances:
        return places * stations * sizeof(float);
    case chart_flow_role_paths:
        return places * sizeof(vector_ribbon_path);
    case chart_flow_role_trails:
        return places * sizeof(vector_ribbon);
    case chart_flow_role_paints:
        return places * sizeof(vector_paint);
    case chart_flow_role_vectors:
    case chart_flow_role_noise:
    case chart_flow_role_streaks:
    case chart_flow_role_density:
    case chart_flow_role_thickness:
    case chart_flow_role_strength:
    case chart_flow_role_knots:
        return 0U;
    }
    return 0U;
}

[[gnu::nothrow]] MEANING("Passes that draw the streaks of a field over the picture asked for, the arrows on it, and trails that run along it") size_t chart_flow_plan(
    const chart_flow_drawing* _Nonnull drawing, SCHEDULING_OUTPUT);

#ifdef __cplusplus
}
#endif
#endif
