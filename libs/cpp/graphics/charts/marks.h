#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/value_scale.h"

#include "cells.h"
#include "frame.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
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

static_assert(sizeof(chart_shape) == 44U && alignof(chart_shape) == 4U);
static_assert(sizeof(chart_marks) == 1648U && __builtin_offsetof(chart_marks, rows) == 176U && __builtin_offsetof(chart_marks, lattice) == 1504U);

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

static_assert(sizeof(chart_cushion) == 16U && sizeof(chart_glow) == 12U);
static_assert(sizeof(chart_bars) == 1592U && __builtin_offsetof(chart_bars, rows) == 176U && __builtin_offsetof(chart_bars, edge) == 1504U && __builtin_offsetof(chart_bars, follow) == 1576U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SHAPES]

MEANING("Half the size of a mark drawn to weigh as much as a disk of a radius, then the share of that box it covers") static inline packed_float3 chart_shape_extent(
    const chart_shape shape, const float radius) {
    const float stretch = SCALAR(sqrt)(shape.aspect);
    const packed_float2 sides = {1.0F / stretch, stretch};
    const float arm = shape.arm * SCALAR(fmin)(sides.x, sides.y);
    const float sector = 0.5F * math_tau / SCALAR(fmax)(shape.corners, 3.0F);
    const float star = SCALAR(fmax)(shape.corners * SCALAR(cos)(sector) * (1.0F - shape.inset) * SCALAR(sin)(sector), 0x1p-4F);
    const float drawn = arm > 0.0F ? 4.0F * arm * (sides.x + sides.y - arm) / (sides.x * sides.y) : shape.corners >= 3.0F ? star : 0.5F * math_tau;
    const bool traced = shape.ink > 0.0F;
    const float area = traced ? shape.ink : drawn;
    const float width = traced ? 0.5F * shape.tile.z : 1.0F;
    const float height = traced ? 0.5F * shape.tile.w : 1.0F;
    const float scale = radius * SCALAR(sqrt)(0.5F * math_tau / area);
    const packed_float3 extent = {scale * width * sides.x, scale * height * sides.y, shading_value_scale_clipped(0.25F * area / (width * height))};
    return extent;
}

MEANING("Edge of an ellipse in its own axes") static inline chart_contour chart_ellipse_edge(const packed_float2 extent, const packed_float2 at) {
    const packed_float2 unit = {at.x / extent.x, at.y / extent.y};
    const packed_float2 rate = {unit.x / extent.x, unit.y / extent.y};
    const float length = SCALAR(sqrt)(unit.x * unit.x + unit.y * unit.y);
    const float steep = SCALAR(sqrt)(rate.x * rate.x + rate.y * rate.y);
    const float interior = SCALAR(fmin)(extent.x, extent.y);
    const float inside = SCALAR(fmin)(length, 1.0F);
    const float scale = interior + inside * inside * (3.0F - 2.0F * inside) * ((steep > 0.0F ? length / steep : interior) - interior);
    const float inverse = steep > 0.0F ? 1.0F / steep : 0.0F;
    const chart_contour contour = {(length - 1.0F) * scale, {inverse * rate.x, inverse * rate.y}, 2.0F * interior};
    return contour;
}

MEANING("Edge of a polygon or star with a point up, in its own axes") static inline chart_contour chart_star_edge(const chart_shape shape, const packed_float2 extent, const packed_float2 at) {
    const packed_float2 unit = {at.x / extent.x, at.y / extent.y};
    const float sector = 0.5F * math_tau / shape.corners;
    const float turn = 2.0F * sector * SCALAR(rint)(PRECISE(atan2)(unit.x, unit.y) / (2.0F * sector));
    const packed_float2 axis = {SCALAR(cos)(turn), SCALAR(sin)(turn)};
    const float beside = unit.x * axis.x - unit.y * axis.y;
    const float side = beside < 0.0F ? -1.0F : 1.0F;
    const float tip = 1.0F - shape.roundness;
    const float valley = SCALAR(cos)(sector) * (1.0F - shape.inset);
    const packed_float2 way = {tip * valley * SCALAR(sin)(sector), tip * valley * SCALAR(cos)(sector) - tip};
    const packed_float2 from = {side * beside, unit.x * axis.y + unit.y * axis.x - tip};
    const float squared = way.x * way.x + way.y * way.y;
    const float along = squared > 0.0F ? shading_value_scale_clipped((from.x * way.x + from.y * way.y) / squared) : 0.0F;
    const packed_float2 apart = {from.x - along * way.x, from.y - along * way.y};
    const float length = SCALAR(sqrt)(apart.x * apart.x + apart.y * apart.y);
    const float outside = way.x * from.y - way.y * from.x < 0.0F ? -1.0F : 1.0F;
    const float inverse = length > 0.0F ? outside / length : 0.0F;
    const packed_float2 normal = {side * inverse * apart.x, inverse * apart.y};
    const packed_float2 rate = {(normal.x * axis.x + normal.y * axis.y) / extent.x, (normal.y * axis.x - normal.x * axis.y) / extent.y};
    const float steep = SCALAR(sqrt)(rate.x * rate.x + rate.y * rate.y);
    const float narrow = SCALAR(fmin)(extent.x, extent.y);
    const float scale = steep > 0.0F ? 1.0F / steep : narrow;
    const chart_contour contour = {scale * (outside * length - shape.roundness), {scale * rate.x, scale * rate.y}, narrow * (1.0F + valley)};
    return contour;
}

MEANING("Edge of a shape in its own axes, right and up, without the distances of an atlas") static inline chart_contour chart_shape_edge(
    const chart_shape shape, const packed_float2 extent, const packed_float2 at) {
    const float arm = shape.arm * SCALAR(fmin)(extent.x, extent.y);
    const float rounded = shape.roundness * arm;
    const chart_sector across = {{0.0F, 0.0F}, {1.0F, 0.0F}, {1.0F, 1.0F}, {extent.x, arm}, {1.0F, 0.0F}, 0.0F, 0.0F, {rounded, rounded, rounded, rounded}, chart_layout_rectangular};
    const chart_sector up = {{0.0F, 0.0F}, {1.0F, 0.0F}, {1.0F, 1.0F}, {arm, extent.y}, {1.0F, 0.0F}, 0.0F, 0.0F, {rounded, rounded, rounded, rounded}, chart_layout_rectangular};
    const chart_contour first = chart_sector_contour(across, at);
    const chart_contour second = chart_sector_contour(up, at);
    return shape.arm > 0.0F ? (first.distance < second.distance ? first : second) : shape.corners < 3.0F ? chart_ellipse_edge(extent, at) : chart_star_edge(shape, extent, at);
}

MEANING("Page from a mark's middle offset by so much to its edge, below 0 inside, for a shape without an atlas. The turn adds to its own")
MEMBER(chart_shape, distance(self:at:radius:turned:)) static inline float
chart_shape_distance(const chart_shape shape, const packed_float2 offset, const float radius, const float turn) {
    const float angle = shape.turn + turn;
    const float cosine = SCALAR(cos)(angle);
    const float sine = SCALAR(sin)(angle);
    const packed_float3 drawn = chart_shape_extent(shape, radius);
    const packed_float2 extent = {drawn.x, drawn.y};
    const packed_float2 at = {cosine * offset.x + sine * offset.y, sine * offset.x - cosine * offset.y};
    return chart_shape_edge(shape, extent, at).distance;
}

// --- [CUSHIONS]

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
#endif
