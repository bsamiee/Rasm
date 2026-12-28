#pragma once

#include "cells.h"
#include "frame.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/shapes.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) chart_constant : uint32_t {
    chart_constant_identified MEANING("True writes the row of each mark, counted from 1, into a second r32Uint target, so a pointer finds the row under it"),
    chart_constant_crowded MEANING("True binds the bins of the lattice, by which marks thin out or give way where many meet")
} chart_constant;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [MARKS]

typedef enum __attribute__((enum_extensibility(closed))) chart_marks_role : uint32_t {
    chart_marks_role_bins MEANING("Bins of the lattice, by which marks thin out or give way. All marks keep their strength without them"),
    chart_marks_role_rows MEANING("Row of each mark in view, in the order of the rows, so a later one still lies on top"),
    chart_marks_role_counts MEANING("Arguments of an indirect draw of them, each a strip of 4 corners")
} chart_marks_role;

typedef struct SUBJECT(form) chart_shape {
    float corners PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Points of the outline, 0 for a disk") USUAL(3.0F, 8.0F);
    float inset PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which the sides are drawn in between two points, as in a star");
    float roundness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the shape its points are rounded by");
    float arm PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Half width of the arms of a cross over their length, 0 for no cross") USUAL(0.0F, 0.5F);
    float aspect PARAMETER(parameter_unit_one, 0x1p-6F, 0x1p6F, "Height over width") USUAL(0.5F, 3.0F);
    float turn PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of the shape itself. A quarter turn over 2 stands four corners as a square");
} chart_shape;

typedef struct chart_mark_columns {
    chart_column across;
    chart_column up;
    chart_column shape MEANING("Place of the shape of each row in the list bound");
    chart_channel radius MEANING("Radius on the page of the disk that covers as much as the mark, so all shapes of one value weigh the same");
    chart_channel turn MEANING("Radians from upright toward the right, as a compass reads a heading");
    chart_channel color MEANING("Straight linear color");
    chart_channel opacity;
} chart_mark_columns;

typedef struct SUBJECT(form) chart_marks {
    chart_frame frame;
    chart_page page;
    chart_mark_columns rows;
    chart_mark_columns earlier MEANING("Columns the marks come from while the data changes");
    chart_lattice lattice MEANING("Cells of the bins bound where marks are crowded");
    chart_crowding crowding;
    packed_float4 outline MEANING("Straight linear color");
    float outline_width PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Width of the outline, centered on the edge") USUAL(0.0F, 4.0F);
    float progress PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way from the earlier columns to the rows. 1 reads the rows alone");
    uint32_t shapes PARAMETER(parameter_unit_one, 1U, 0xFFFFFFFFU, "Shapes bound");
    uint32_t count MEANING("Rows of the longer of the two states");
} chart_marks;

// --- [BARS]

typedef enum __attribute__((enum_extensibility(closed))) chart_follow : uint32_t {
    chart_follow_row MEANING("One color for the whole bar, by its own column"),
    chart_follow_rise MEANING("One color by the way from the low to the high end up, so a fall has a color of its own"),
    chart_follow_across MEANING("The place across under each pixel, so the color runs along the bar"),
    chart_follow_up
} chart_follow;

typedef struct chart_bar_columns {
    chart_column across_low;
    chart_column across_high;
    chart_column up_low;
    chart_column up_high;
    chart_channel color MEANING("Straight linear color");
    chart_channel opacity;
} chart_bar_columns;

typedef struct chart_cushion {
    packed_float2 slope MEANING("Slope across and up at the low ends of the frame");
    packed_float2 curvature MEANING("Change of that slope from the low ends to the high");
} chart_cushion;

typedef struct SUBJECT(light) chart_glow {
    float radius PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Page from the edge over which it fades, 0 for none") USUAL(0.0F, 24.0F);
    float strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Opacity at the edge");
    float falloff PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Times it halves over that way") USUAL(1.0F, 6.0F);
} chart_glow;

typedef struct SUBJECT(form) chart_bars {
    chart_frame frame;
    chart_page page;
    chart_bar_columns rows;
    chart_bar_columns earlier MEANING("Columns the bars come from while the data changes");
#ifdef __METAL_VERSION__
    const device chart_cushion* cushions;
#else
    uint64_t cushions MEANING("GPU address of the cushion of each row, 0 for flat bars");
#endif
    chart_edge edge;
    packed_float3 light MEANING("Unit direction toward the light: across, up and out of the page");
    float ambient PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light a side facing away keeps") USUAL(0.1F, 0.6F);
    packed_float4 outline MEANING("Straight linear color");
    float outline_width PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Width of the outline, centered on the edge") USUAL(0.0F, 4.0F);
    float progress PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way from the earlier columns to the rows. 1 reads the rows alone");
    chart_follow follow;
    chart_glow glow MEANING("Light around each bar in its own color");
} chart_bars;

static_assert(sizeof(chart_shape) == 24U && alignof(chart_shape) == 4U);
static_assert(sizeof(chart_mark_columns) == 624U && alignof(chart_mark_columns) == 8U && __builtin_offsetof(chart_mark_columns, radius) == 144U);
static_assert(sizeof(chart_marks) == 1568U && __builtin_offsetof(chart_marks, rows) == 176U && __builtin_offsetof(chart_marks, lattice) == 1424U);
static_assert(sizeof(chart_bar_columns) == 432U && alignof(chart_bar_columns) == 8U && sizeof(chart_cushion) == 16U);
static_assert(sizeof(chart_glow) == 12U && sizeof(chart_bars) == 1136U && __builtin_offsetof(chart_bars, cushions) == 1040U && __builtin_offsetof(chart_bars, follow) == 1120U);

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Cushion of a tile that rises inside its parent, by the shares of the frame it covers") static inline chart_cushion chart_cushion_within(
    const chart_cushion parent, const chart_interval tile, const float height) {
    const float across = tile.high.x - tile.low.x;
    const float up = tile.high.y - tile.low.y;
    const float bend_across = -8.0F * height / (across * across);
    const float bend_up = -8.0F * height / (up * up);
    const chart_cushion cushion = {
        {parent.slope.x - bend_across * 0.5F * (tile.low.x + tile.high.x), parent.slope.y - bend_up * 0.5F * (tile.low.y + tile.high.y)},
        {parent.curvature.x + bend_across, parent.curvature.y + bend_up}
    };
    return cushion;
}

#ifndef __METAL_VERSION__

// --- [PLANS]

typedef struct chart_marks_drawing {
    chart_marks marks;
    const chart_shape* _Nullable shapes;
} chart_marks_drawing;

static_assert(sizeof(chart_marks_drawing) == 1576U && alignof(chart_marks_drawing) == 8U);

[[gnu::nothrow]]
MEANING("Passes that list the marks in view, so a chart of ten million draws only those a person sees. The columns stay where they are, so the caller keeps their memory on the GPU") size_t
chart_marks_plan(const chart_marks_drawing* _Nonnull drawing, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#else
namespace charts {

static inline auto shape_extent(const chart_shape shape) -> float2 {
    const float half_sector = M_PI_F / metal::max(shape.corners, 3.0F);
    const float polygon = shape.corners * metal::cos(half_sector) * (1.0F - shape.inset) * metal::sin(half_sector);
    const float area = shape.arm > 0.0F ? 4.0F * shape.arm * (2.0F - shape.arm) : shape.corners >= 3.0F ? metal::max(polygon, 0x1p-4F) : M_PI_F;
    return metal::sqrt(M_PI_F / area) * float2(metal::rsqrt(shape.aspect), metal::sqrt(shape.aspect));
}

template <typename Draw>
[[gnu::always_inline]] static inline auto shape_drawn(const chart_shape shape, const float radius, const Draw draw) {
    const float2 extent = radius * shape_extent(shape);
    const float arm = shape.arm * metal::min(extent.x, extent.y);
    const Shape_bounds star{extent, metal::saturate(M_PI_4_F * radius * radius / (extent.x * extent.y))};
    return shape.arm > 0.0F       ? draw(cross_bars(extent, arm, shape.roundness * arm), Shape_bounds::cross(extent, arm))
           : shape.corners < 3.0F ? draw(superellipse(extent, 2.0F), Shape_bounds::disc(extent))
                                  : draw(star_polygon(extent, shape.corners, shape.inset, shape.roundness), star);
}

}
#endif
