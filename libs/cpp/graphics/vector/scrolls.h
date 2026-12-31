#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/paths.h"

#include "outlines.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) vector_scroll_order : uint32_t {
    vector_scroll_order_longest MEANING("Prefer the longest clear approach to the empty circle"),
    vector_scroll_order_rank MEANING("Prefer a joint on the lowest rank, then the longest approach"),
    vector_scroll_order_tip MEANING("Continue the newest stem that reaches the circle")
} vector_scroll_order;

typedef struct SUBJECT(pattern) vector_scroll {
    float width PARAMETER(parameter_unit_drawing, 0x1p-126F, __FLT_MAX__, "Full width of the first stem at full pressure");
    float clearance PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Clear space between stems and beside the boundary");
    float reach PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Extent on either side of the guide when no boundary is drawn");
    float leaf PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Largest diameter of a leaf at the first rank");
    float angle PARAMETER(parameter_unit_radian, 0.01F, 1.5707964F, "Angle at which a branch leaves a stem") USUAL(0.6108652F, 1.134464F);
    float turn PARAMETER(parameter_unit_radian, -__FLT_MAX__, __FLT_MAX__, "Signed sweep of the first curl. The next turns the other way. Tight curls stop before the turns touch");
    float shrink PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Largest radius of a daughter curl and size of its leaves as shares of the parent");
    float taper PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the stem width kept from one rank to the next");
    float balance PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Stop when the largest gap is at most this many times the median gap. 0 fills down to the clearance");
    packed_float2 axis PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Stem direction through the widest gap, clipped at the outline. Zero starts with a curl. A guide takes precedence");
    uint32_t ranks MEANING("Number of ranks to draw, starting with the guide or the first curl");
    vector_scroll_order order;
} vector_scroll;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]]
MEANING("Grow into the largest gaps found in an even-odd region or a strip along a guide. An empty drawing omits either. Leaves repeat by rank in a unit disk about (1,0), based at the origin. "
        "Width knots give pressure from 0 to 1 along a stem, smooth between knots. Returns bytes for an 8-byte aligned block beginning with vector_paths. "
        "Each sample carries half width, rank, turn sign and a contour start flag in values.") size_t
vector_paths_scroll(const vector_scroll* scroll,
    const vector_paths* region,
    const vector_paths* guide,
    const vector_paths* _Nullable COUNTED_BY(leaf_count) leaves,
    size_t leaf_count,
    const field_knot* _Nullable COUNTED_BY(width_count) widths,
    size_t width_count,
    void* _Nullable SIZED_BY(size) storage,
    size_t size,
    scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Write one stroke waypoint per pen sample of the scroll, scaling each place and half width by the meters in one path unit") void vector_scroll_waypoints(
    const vector_paths* paths, float unit, field_waypoint* waypoints);

#pragma clang assume_nonnull end

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif
