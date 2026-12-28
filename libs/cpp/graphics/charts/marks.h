#pragma once

#include "cells.h"
#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "frame.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/shapes.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [MARKS]

typedef struct SUBJECT(form) chart_shape {
    float corners PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Points of the outline, 0 for a disk") USUAL(3.0F, 8.0F);
    float inset PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which the sides are drawn in between two points, as in a star");
    float roundness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the shape its points are rounded by");
    float arm PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Half width of the arms of a cross over their length, 0 for no cross") USUAL(0.0F, 0.5F);
    float aspect PARAMETER(parameter_unit_one, 0x1p-6F, 0x1p6F, "Height over width") USUAL(0.5F, 3.0F);
    float turn PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of the shape itself. A quarter turn over 2 stands four corners as a square");
    packed_float4 tile MEANING("Left, top, width and height in texels of the distance atlas, zero for a geometric mark");
    float ink MEANING("Area of the drawn mark in square texels, so equal values cover equal areas");
} chart_shape;

typedef struct SUBJECT(form) chart_marks {
    chart_frame frame;
    chart_page page;
    chart_rows rows;
    chart_rows earlier MEANING("Rows the marks come from while the data changes");
    chart_lattice lattice MEANING("Cells of the bins bound where marks are crowded");
    chart_crowding crowding;
    packed_float4 outline MEANING("Straight linear color");
    float outline_width PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Width of the outline, centered on the edge") USUAL(0.0F, 4.0F);
    float progress PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way from the earlier columns to the rows. 1 reads the rows alone");
    uint32_t shapes PARAMETER(parameter_unit_one, 1U, 0xFFFFFFFFU, "Shapes bound");
} chart_marks;

// --- [BARS]

typedef enum __attribute__((enum_extensibility(closed))) chart_follow : uint32_t {
    chart_follow_row MEANING("One color for the whole bar, by its own column"),
    chart_follow_rise MEANING("One color by the way from the low to the high end up, so a fall has a color of its own"),
    chart_follow_across MEANING("The place across under each pixel, so the color runs along the bar"),
    chart_follow_up
} chart_follow;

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
    chart_rows rows;
    chart_rows earlier MEANING("Rows the bars come from while the data changes");
    chart_edge edge;
    packed_float3 light MEANING("Unit direction toward the light: across, up and out of the page");
    float ambient PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light a side facing away keeps") USUAL(0.1F, 0.6F);
    packed_float4 outline MEANING("Straight linear color");
    float outline_width PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Width of the outline, centered on the edge") USUAL(0.0F, 4.0F);
    float progress PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way from the earlier columns to the rows. 1 reads the rows alone");
    chart_follow follow;
    chart_glow glow MEANING("Light around each bar in its own color");
} chart_bars;

static_assert(sizeof(chart_shape) == 44U && alignof(chart_shape) == 4U);
static_assert(sizeof(chart_marks) == 1648U && __builtin_offsetof(chart_marks, rows) == 176U && __builtin_offsetof(chart_marks, lattice) == 1504U);
static_assert(sizeof(chart_cushion) == 16U && sizeof(chart_glow) == 12U);
static_assert(sizeof(chart_bars) == 1592U && __builtin_offsetof(chart_bars, rows) == 176U && __builtin_offsetof(chart_bars, edge) == 1504U && __builtin_offsetof(chart_bars, follow) == 1576U);

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Cushion of a tile that rises inside its parent, by the shares of the frame it covers") MEMBER(chart_cushion, raised(self:over:by:)) static inline chart_cushion chart_cushion_within(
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

[[gnu::nothrow]]
MEANING("Passes that list the marks in view and draw those, in the order of their rows, so a chart of ten million draws only what a person sees. The columns stay where they are, so the caller keeps "
        "their memory on the GPU") RECORD(chart_ink_role) size_t
    chart_marks_plan(const chart_marks* _Nonnull marks, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Draws a bar for each row, in their order") RECORD(chart_ink_role) size_t
    chart_bars_plan(const chart_bars* _Nonnull bars, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#else
namespace graphics::charts {

static inline auto shape_extent(const chart_shape shape) -> float2 {
    const float half_sector = M_PI_F / metal::max(shape.corners, 3.0F);
    const float polygon = shape.corners * metal::cos(half_sector) * (1.0F - shape.inset) * metal::sin(half_sector);
    const float area = shape.arm > 0.0F ? 4.0F * shape.arm * (2.0F - shape.arm) : shape.corners >= 3.0F ? metal::max(polygon, 0x1p-4F) : M_PI_F;
    const float2 extent = shape.ink > 0.0F ? 0.5F * float4(shape.tile).zw * metal::sqrt(M_PI_F / shape.ink) : float2(metal::sqrt(M_PI_F / area));
    return extent * float2(metal::rsqrt(shape.aspect), metal::sqrt(shape.aspect));
}

template <typename Draw>
static inline auto shape_drawn(const chart_shape shape, const float radius, const Draw draw) {
    const float2 extent = radius * shape_extent(shape);
    const float arm = shape.arm * metal::min(extent.x, extent.y);
    const Shape_bounds star{extent, metal::saturate(M_PI_4_F * radius * radius / (extent.x * extent.y))};
    return shape.arm > 0.0F       ? draw(cross_bars(extent, arm, shape.roundness * arm), Shape_bounds::cross(extent, arm))
           : shape.corners < 3.0F ? draw(superellipse(extent, 2.0F), Shape_bounds::disc(extent))
                                  : draw(star_polygon(extent, shape.corners, shape.inset, shape.roundness), star);
}

}
#endif
