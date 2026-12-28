#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/value_scale.h"
#ifndef __METAL_VERSION__
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { chart_flow_most_steps = 32U, chart_flow_tile = 256U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) chart_flow_role : uint32_t {
    chart_flow_role_vectors MEANING("Vector of the field at each texel in x and y. Not a number where nothing was measured"),
    chart_flow_role_noise MEANING("Tile the streaks are drawn from, which stays as long as their seed does"),
    chart_flow_role_arrows MEANING("A chart_arrow for each place, row after row, as many as chart_flow_arrows_over gives for the page"),
    chart_flow_role_streaks MEANING("Length of the vector in x, how much of a pixel was measured in y, and the tone of its streak in z")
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
    float reference PARAMETER(parameter_unit_one, 0x1p-126F, INFINITY, "Length of a strong vector. Weaker ones give way to it where two texels meet");
    float length PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Way a streak runs to each side") USUAL(4.0F, 64.0F);
    float grain PARAMETER(parameter_unit_pixel, 0.5F, INFINITY, "Width of a streak") USUAL(1.0F, 4.0F);
    float contrast PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Difference between dark and light streaks") USUAL(0.5F, 3.0F);
    float phase PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Ripples that have passed along each streak");
    float ripple PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength of the ripple that shows which way a streak runs") USUAL(0.0F, 0.6F);
    float spacing PARAMETER(parameter_unit_pixel, 1.0F, INFINITY, "Way from one arrow to the next. It moves by powers of 2 of the field, so arrows stay on it while the page pans") USUAL(12.0F, 48.0F);
    uint32_t steps PARAMETER(parameter_unit_one, 1U, chart_flow_most_steps, "Steps to each side") USUAL(8U, 24U);
    uint32_t columns MEANING("Arrows in a row, by chart_flow_arrows_over. The plan works it out");
    chart_direction direction;
    uint32_t seed SEED("Draw of the streaks");
    uint32_t reserved;
} chart_flow;

typedef struct SUBJECT(form) chart_arrow {
    packed_float2 at MEANING("Page point");
    float turn PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Heading from the top of the page toward its right, not a number where nothing was measured");
    float length MEANING("Mean length of the vectors around the arrow");
} chart_arrow;

static_assert(sizeof(chart_flow) == 72U && alignof(chart_flow) == 4U);
static_assert(sizeof(chart_arrow) == 16U && alignof(chart_arrow) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Texels from one arrow to the next along one axis") static inline float chart_flow_pitch(const float spacing, const float step) {
    const float level = SCALAR(log2)(spacing * SCALAR(fabs)(step));
    return SCALAR(exp2)(SCALAR(floor)(level + 0.5F));
}

MEANING("Columns and rows of arrows that cover a page") static inline packed_float2 chart_flow_arrows_over(const chart_flow flow, const float width, const float height) {
    const float across = width * SCALAR(fabs)(flow.step.x) / chart_flow_pitch(flow.spacing, flow.step.x);
    const float down = height * SCALAR(fabs)(flow.step.y) / chart_flow_pitch(flow.spacing, flow.step.y);
    const packed_float2 arrows = {SCALAR(ceil)(across) + 1.0F, SCALAR(ceil)(down) + 1.0F};
    return arrows;
}

#ifndef __METAL_VERSION__

// --- [PLANS]

typedef struct chart_flow_drawing {
    chart_flow flow;
    uint32_t width MEANING("Texels of the field");
    uint32_t height;
} chart_flow_drawing;

static_assert(sizeof(chart_flow_drawing) == 80U && alignof(chart_flow_drawing) == 4U);

[[gnu::nothrow]] MEANING("Passes that draw the streaks of a field over the picture asked for, and the arrows on it") size_t chart_flow_plan(
    const chart_flow_drawing* _Nonnull drawing, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
