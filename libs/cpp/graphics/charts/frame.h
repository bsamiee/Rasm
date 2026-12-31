#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/value_scale.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/shapes.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PAGE]

typedef enum __attribute__((enum_extensibility(closed))) chart_layout : uint32_t {
    chart_layout_rectangular,
    chart_layout_round MEANING("Across turns about a center and up runs outward from it")
} chart_layout;

typedef struct chart_frame {
    shading_value_scale across;
    shading_value_scale up;
    packed_float2 origin MEANING("Page point at the low end of both scales, or the center of a round frame");
    packed_float2 extent MEANING("Way on the page from there to the high ends, or the inner and outer radius of a round frame");
    float start PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction of the low end across in a round frame, turning from the right of the page to its bottom");
    float sweep PARAMETER(parameter_unit_radian, -6.2831855F, 6.2831855F, "Turn from there to the high end");
    chart_layout layout;
} chart_frame;

typedef struct chart_page {
    packed_float4x4 clip MEANING("Page, right and down in pixels or any other unit, to clip space. A plane of a model stands the chart there");
    packed_float2 extent MEANING("Pixels of the target across and down");
    shading_color_encoding encoding MEANING("Encoding of the target");
} chart_page;

typedef struct chart_interval {
    packed_float2 low MEANING("Shares across and up where it begins");
    packed_float2 high;
} chart_interval;

typedef struct chart_edge {
    packed_float4 corners MEANING("Radius on the page of the corners at the low end up, first at the low end across, then of the two at the high end. A great radius makes a half circle");
    packed_float2 gap PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Page left open between two neighbors across and up") USUAL(0.0F, 8.0F);
    packed_float2 least PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Page an interval covers at least, so one of no length draws a line") USUAL(0.0F, 2.0F);
} chart_edge;

typedef struct chart_sector {
    packed_float2 center MEANING("Middle of a box, or the point a ring turns about");
    packed_float2 heading MEANING("Direction of its middle from there, right for a box");
    packed_float2 sides MEANING("Way its own axes run as the scales rise, 1 or -1");
    packed_float2 extent MEANING("Half its size, or half its turn and half its thickness");
    packed_float2 end MEANING("Cosine and sine of half its turn");
    float middle MEANING("Radius halfway between its rings, 0 for a box");
    float gap MEANING("Page left open beside each end of a ring");
    packed_float4 corners;
    chart_layout layout;
} chart_sector;

typedef struct chart_contour {
    float distance MEANING("Page to the nearest edge, below 0 inside");
    packed_float2 slope MEANING("Change of that distance along both axes");
    float width MEANING("Page across the figure behind that edge");
} chart_contour;

static_assert(sizeof(chart_frame) == 100U && alignof(chart_frame) == 4U && __builtin_offsetof(chart_frame, origin) == 72U);
static_assert(sizeof(chart_page) == 76U && alignof(chart_page) == 4U);
static_assert(sizeof(chart_interval) == 16U && sizeof(chart_edge) == 32U);

// --- [COLUMNS]

typedef enum __attribute__((enum_extensibility(closed))) chart_scalar : uint32_t {
    chart_scalar_constant MEANING("One number for every row"),
    chart_scalar_row MEANING("Number of the row itself"),
    chart_scalar_float16,
    chart_scalar_float32,
    chart_scalar_float64,
    chart_scalar_int8,
    chart_scalar_int16,
    chart_scalar_int32,
    chart_scalar_int64,
    chart_scalar_uint8,
    chart_scalar_uint16,
    chart_scalar_uint32,
    chart_scalar_uint64
} chart_scalar;

typedef struct chart_column {
    DEVICE_POINTER(uchar) values MEANING("GPU address of the first number");
    DEVICE_POINTER(uchar) present MEANING("GPU address of one bit for each number, set where there is one, as Arrow keeps them. 0 where none is missing");
    packed_float2 origin MEANING("Taken from each number as the sum of two, so a time in seconds keeps its fraction");
    float number MEANING("Number of every row in a constant column");
    uint32_t stride PARAMETER(parameter_unit_one, 0U, 0xFFFFFFFFU, "Bytes from one number to the next");
    uint32_t first MEANING("Place of row 0 in the memory. Rows run on from its end to its start");
    uint32_t capacity MEANING("Numbers the memory holds, 0 where rows never run on");
    chart_scalar scalar;
    uint32_t count MEANING("Rows it states. Any past them is missing. 0 for no limit");
} chart_column;

typedef struct chart_channel {
    chart_column column;
    shading_texture_table ranks MEANING("Values in rising order, for a ranked scale");
    shading_value_scale scale;
    uint32_t first MEANING("Its first knot among those bound. They hold what the drawing takes at each share of the scale: a size, a turn or a color");
    uint32_t knots MEANING("Knots it has. Without any the drawing takes the share itself, which a scale from 0 to 1 makes the number");
    field_blend blend;
} chart_channel;

typedef struct chart_rows {
    chart_column across MEANING("Place of a point or start of an interval. Lines follow row order, including steps and changes of direction");
    chart_column up MEANING("A missing number leaves a gap in a line");
    chart_column across_end MEANING("Where an interval ends");
    chart_column up_end;
    chart_column shape MEANING("Place of the shape of each row in the list bound");
    chart_channel radius MEANING("Radius on the page of the disk that covers as much as the mark, so all shapes of one value weigh the same");
    chart_channel turn MEANING("Radians from upright toward the right, as a compass reads a heading");
    chart_channel color MEANING("Straight linear color");
    chart_channel opacity;
    uint32_t count MEANING("Rows drawn, which can differ between two states of a chart");
    uint32_t anchored PARAMETER(parameter_unit_one, 0U, 1U, "1 measures a line on from the picture before, 0 from where it enters the page, as a taper needs");
} chart_rows;

static_assert(sizeof(chart_column) == 48U && alignof(chart_column) == 8U);
static_assert(__builtin_offsetof(chart_column, origin) == 16U && __builtin_offsetof(chart_column, stride) == 28U);
static_assert(sizeof(chart_channel) == 104U && __builtin_offsetof(chart_channel, scale) == 56U && __builtin_offsetof(chart_channel, first) == 92U);
static_assert(sizeof(chart_rows) == 664U && alignof(chart_rows) == 8U && __builtin_offsetof(chart_rows, radius) == 240U && __builtin_offsetof(chart_rows, count) == 656U);

// --- [ROLES]

typedef enum __attribute__((enum_extensibility(closed))) chart_ink_role : uint32_t {
    chart_ink_role_picture MEANING("Target the marks, bars or band are laid over"),
    chart_ink_role_knots MEANING("The field_knot rows of every channel, one after another. Not read where no channel has any"),
    chart_ink_role_shapes MEANING("A chart_shape for each shape the marks name"),
    chart_ink_role_bins MEANING("Bins of the lattice, by which marks thin out or give way. All marks keep their strength without them"),
    chart_ink_role_cushions MEANING("A chart_cushion for each bar. Bars lie flat without them"),
    chart_ink_role_buckets MEANING("A chart_bucket for each bar of a waveform. Bars without a sample stay out, and the others are cut to the frame"),
    chart_ink_role_atlas MEANING("Signed distances in texels from vector_multichannel_distance. Each drawn shape names its tile"),
    chart_ink_role_paths MEANING("The vector_ribbon_path of each series, through the last one a band names"),
    chart_ink_role_joints MEANING("The vector_joint rows of those paths, whose width lies below 0 where a run ends")
} chart_ink_role;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLACES]

MEANING("Page point at a share of each scale") MEMBER(chart_frame, point(self:across:up:)) static inline packed_float2 chart_frame_point(const chart_frame frame, const float across, const float up) {
    const float angle = frame.start + frame.sweep * across;
    const float radius = frame.extent.x + (frame.extent.y - frame.extent.x) * up;
    const bool turning = frame.layout == chart_layout_round;
    const packed_float2 point = {frame.origin.x + (turning ? radius * SCALAR(cos)(angle) : frame.extent.x * across), frame.origin.y + (turning ? radius * SCALAR(sin)(angle) : frame.extent.y * up)};
    return point;
}

MEANING("Shares of the two scales under a point of the page") MEMBER(chart_frame, shares(self:right:down:)) static inline packed_float2 chart_frame_shares(
    const chart_frame frame, const float right, const float down) {
    const float x = right - frame.origin.x;
    const float y = down - frame.origin.y;
    const float side = frame.sweep < 0.0F ? -1.0F : 1.0F;
    const float turned = side * (SCALAR(atan2)(y, x) - frame.start) / math_tau;
    const float whole = math_tau / SCALAR(fabs)(frame.sweep);
    const float ahead = (turned - SCALAR(floor)(turned)) * whole;
    const float around = ahead > 0.5F * (1.0F + whole) ? ahead - whole : ahead;
    const float outward = (SCALAR(sqrt)(x * x + y * y) - frame.extent.x) / (frame.extent.y - frame.extent.x);
    const bool turning = frame.layout == chart_layout_round;
    const packed_float2 shares = {turning ? around : x / frame.extent.x, turning ? outward : y / frame.extent.y};
    return shares;
}

MEANING("Share of a value, infinite for one that is missing or has no place on its scale") MEMBER(chart_frame, share(on:of:)) static inline float chart_value_share(
    const shading_value_scale scale, const float value) {
#ifdef __METAL_VERSION__
#pragma METAL fp math_mode(safe)
#endif
    const float coordinate = shading_value_scale_coordinate(scale, value);
    const packed_float3 axis = shading_value_scale_axis(scale);
    const bool placed = SCALAR(fabs)(value) <= __FLT_MAX__ && SCALAR(fabs)(coordinate) <= __FLT_MAX__ && SCALAR(fabs)(axis.x) <= __FLT_MAX__ && SCALAR(fabs)(axis.y) <= __FLT_MAX__;
    const float unit = SCALAR(fabs)(axis.y - axis.x) <= __FLT_MAX__ && SCALAR(fabs)(coordinate - axis.x) <= __FLT_MAX__ ? 1.0F : 0.5F;
    const packed_float3 held = {unit * axis.x, unit * axis.y, axis.z};
    const float share = scale.period > 0.0F ? shading_value_scale_share(scale, value) : shading_value_scale_share_at(held, unit * coordinate);
    return placed ? share : INFINITY;
}

MEANING("Page point of a pair of values") MEMBER(chart_frame, place(self:across:up:)) static inline packed_float2 chart_frame_place(const chart_frame frame, const float across, const float up) {
    return chart_frame_point(frame, chart_value_share(frame.across, across), chart_value_share(frame.up, up));
}

MEANING("Values under a point of the page") MEMBER(chart_frame, values(self:right:down:)) static inline packed_float2 chart_frame_values(const chart_frame frame, const float right, const float down) {
    const packed_float2 shares = chart_frame_shares(frame, right, down);
    const packed_float2 values = {shading_value_scale_value(frame.across, shares.x), shading_value_scale_value(frame.up, shares.y)};
    return values;
}

MEANING("Shares up of a bar between two values, cut to the frame. Infinite where a value is missing or the bar misses the frame")
MEMBER(chart_frame, heights(self:from:to:)) static inline packed_float2
chart_frame_heights(const chart_frame frame, const float from, const float to) {
#ifdef __METAL_VERSION__
#pragma METAL fp math_mode(safe)
#endif
    const float low = SCALAR(fmin)(frame.up.lowest, frame.up.highest);
    const float high = SCALAR(fmax)(frame.up.lowest, frame.up.highest);
    const bool met = SCALAR(fabs)(from) <= __FLT_MAX__ && SCALAR(fabs)(to) <= __FLT_MAX__ && (from >= low || to >= low) && (from <= high || to <= high);
    const float start = SCALAR(fmin)(SCALAR(fmax)(from, low), high);
    const float end = SCALAR(fmin)(SCALAR(fmax)(to, low), high);
    const packed_float2 heights = {met ? chart_value_share(frame.up, start) : INFINITY, met ? chart_value_share(frame.up, end) : INFINITY};
    return heights;
}

MEANING("Shares of both ends of a bar, optionally clipped to the vertical scale") MEMBER(chart_frame, shares(self:from:to:clipped:)) METAL_INLINE packed_float4 chart_frame_interval(
    const chart_frame frame, const packed_float2 from, const packed_float2 to, const bool clipped) {
    const packed_float2 full = {chart_value_share(frame.up, from.y), chart_value_share(frame.up, to.y)};
    const packed_float2 up = clipped ? chart_frame_heights(frame, from.y, to.y) : full;
    const packed_float4 shares = {chart_value_share(frame.across, from.x), up.x, chart_value_share(frame.across, to.x), up.y};
    return shares;
}

#ifndef __METAL_VERSION__

MEANING("Length on the page of both scales, around a center that of the outermost turn and the way from one radius to the other")
PROPERTY(chart_frame, lengths) static inline packed_float2 chart_frame_lengths(const chart_frame frame) {
    const bool turning = frame.layout == chart_layout_round;
    const float outermost = __builtin_fmaxf(frame.extent.x, frame.extent.y);
    const packed_float2 lengths = {__builtin_fabsf(turning ? frame.sweep * outermost : frame.extent.x), __builtin_fabsf(turning ? frame.extent.y - frame.extent.x : frame.extent.y)};
    return lengths;
}

MEANING("Page whose units are the pixels of a target") MEMBER(chart_page, init(width:height:encoding:)) static inline chart_page chart_page_flat(
    const float width, const float height, const shading_color_encoding encoding) {
    const chart_page page = {{{{2.0F / width, 0.0F, 0.0F, 0.0F}, {0.0F, -2.0F / height, 0.0F, 0.0F}, {0.0F, 0.0F, 1.0F, 0.0F}, {-1.0F, 1.0F, 0.0F, 1.0F}}}, {width, height}, encoding};
    return page;
}

#endif

// --- [CONTOURS]

MEANING("Box or part of a ring an interval covers") MEMBER(chart_frame, sector(self:over:edge:)) METAL_INLINE chart_sector chart_sector_over(
    const chart_frame frame, const chart_interval interval, const chart_edge edge) {
    const bool turning = frame.layout == chart_layout_round;
    const float across = 0.5F * (interval.low.x + interval.high.x);
    const float up = 0.5F * (interval.low.y + interval.high.y);
    const float way = (turning ? frame.sweep : frame.extent.x) * (interval.high.x - interval.low.x);
    const float rise = (turning ? frame.extent.y - frame.extent.x : frame.extent.y) * (interval.high.y - interval.low.y);
    const float middle = turning ? frame.extent.x + (frame.extent.y - frame.extent.x) * up : 0.0F;
    const float whole = 0.5F * SCALAR(fabs)(way);
    const float narrow = !turning ? 0.5F * edge.least.x : middle > 0.0F ? 0.5F * edge.least.x / middle : 0.0F;
    const float reach = SCALAR(fmax)(turning ? whole : whole - 0.5F * edge.gap.x, narrow);
    const float angle = frame.start + frame.sweep * across;
    const chart_sector sector = {
        {frame.origin.x + (turning ? 0.0F : frame.extent.x * across), frame.origin.y + (turning ? 0.0F : frame.extent.y * up)},
        {turning ? SCALAR(cos)(angle) : 1.0F, turning ? SCALAR(sin)(angle) : 0.0F},
        {way < 0.0F ? -1.0F : 1.0F, rise < 0.0F ? -1.0F : 1.0F},
        {reach, SCALAR(fmax)(0.5F * (SCALAR(fabs)(rise) - edge.gap.y), 0.5F * edge.least.y)},
        {turning ? SCALAR(cos)(reach) : 1.0F, turning ? SCALAR(sin)(reach) : 0.0F},
        middle,
        turning && whole > narrow ? 0.5F * edge.gap.x : 0.0F,
        edge.corners,
        frame.layout
    };
    return sector;
}

MEANING("Radius of the corner nearest a place beside its middle, as far as the sector has room") MEMBER(chart_sector, rounding(self:beside:outward:)) static inline float chart_sector_rounding(
    const chart_sector sector, const float beside, const float outward) {
    const float breadth = sector.layout == chart_layout_round ? sector.middle * sector.extent.x : sector.extent.x;
    const float room = SCALAR(fmax)(SCALAR(fmin)(breadth, sector.extent.y), 0.0F);
    const bool after = beside * sector.sides.x > 0.0F;
    const float low = after ? sector.corners.y : sector.corners.x;
    const float high = after ? sector.corners.w : sector.corners.z;
    return SCALAR(fmin)(SCALAR(fmax)(outward * sector.sides.y > 0.0F ? high : low, 0.0F), room);
}

MEANING("Edge of a sector from a place in its own axes, along its heading and a quarter turn on") MEMBER(chart_sector, contour(self:at:)) static inline chart_contour chart_sector_contour(
    const chart_sector sector, const packed_float2 at) {
    const bool turning = sector.layout == chart_layout_round;
    const float length = turning ? SCALAR(sqrt)(at.x * at.x + at.y * at.y) : 0.0F;
    const float outward = turning ? length - sector.middle : at.y;
    const float beside = turning ? at.y : at.x;
    const float breadth = turning ? sector.middle * sector.extent.x : sector.extent.x;
    const float radius = chart_sector_rounding(sector, beside, outward);
    const float side = beside < 0.0F ? -1.0F : 1.0F;
    const float rise = outward < 0.0F ? -1.0F : 1.0F;
    const float turned = length > 0.0F ? rise / length : 0.0F;
    const bool closed = turning && sector.extent.x >= 0.5F * math_tau;
    const float along = turning ? side * at.y * sector.end.x - at.x * sector.end.y + sector.gap : side * at.x - sector.extent.x;
    const packed_float2 along_slope = {turning ? -sector.end.y : side, turning ? side * sector.end.x : 0.0F};
    const packed_float2 outward_slope = {turning ? turned * at.x : 0.0F, turning ? turned * at.y : rise};
    const float first = closed ? -__FLT_MAX__ : along + radius;
    const float second = rise * outward - sector.extent.y + radius;
    const bool rounded = first > 0.0F && second > 0.0F;
    const float apart = rounded ? SCALAR(sqrt)(first * first + second * second) : SCALAR(fmax)(first, second);
    const float before = rounded ? first / apart : first > second ? 1.0F : 0.0F;
    const float after = rounded ? second / apart : 1.0F - before;
    const packed_float2 slope = {before * along_slope.x + after * outward_slope.x, before * along_slope.y + after * outward_slope.y};
    const chart_contour contour = {apart - radius, slope, 2.0F * SCALAR(fmin)(breadth, sector.extent.y)};
    return contour;
}

MEANING("Edge of a sector from a point of the page") MEMBER(chart_sector, contour(self:right:down:)) static inline chart_contour chart_sector_edge(
    const chart_sector sector, const float right, const float down) {
    const float x = right - sector.center.x;
    const float y = down - sector.center.y;
    const packed_float2 at = {sector.heading.x * x + sector.heading.y * y, sector.heading.x * y - sector.heading.y * x};
    const chart_contour held = chart_sector_contour(sector, at);
    const packed_float2 slope = held.slope;
    const chart_contour contour = {held.distance, {sector.heading.x * slope.x - sector.heading.y * slope.y, sector.heading.y * slope.x + sector.heading.x * slope.y}, held.width};
    return contour;
}

MEANING("Page from a point to the edge of a bar, below 0 inside. Infinite where the bar covers no page") MEMBER(chart_frame, distance(self:right:down:to:edge:)) METAL_INLINE float
chart_interval_distance(const chart_frame frame, const float right, const float down, const chart_interval interval, const chart_edge edge) {
    const chart_sector sector = chart_sector_over(frame, interval, edge);
    return sector.extent.x > 0.0F && sector.extent.y > 0.0F ? chart_sector_edge(sector, right, down).distance : INFINITY;
}

#ifdef __METAL_VERSION__

namespace graphics::charts {

// --- [TYPES] ---------------------------------------------------------------------------

struct Page {
    metal::float4x4 clip;
    float2 extent;
    shading_color_encoding encoding;

    explicit Page(const chart_page held)
        : clip(transform(held.clip)), extent(held.extent), encoding(held.encoding) {}

    auto at(const float2 point) const thread -> float4 { return clip * float4(point, 0.0F, 1.0F); }

    auto pixel(const float2 point) const thread -> float {
        const float4 place = at(point);
        const auto moved = [&](const float4 rate) { return metal::length(0.5F * extent * (rate.xy * place.w - place.xy * rate.w)) / (place.w * place.w); };
        const float least = metal::min(moved(clip[0]), moved(clip[1]));
        return place.w > 0.0F && least > 0.0F ? 1.0F / least : 0.0F;
    }

    auto ink(const float4 straight) const thread -> float4 { return premultiply(float4(display_encoded(straight.rgb, encoding), straight.a)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLACES]

static inline auto shares_at(const chart_frame frame, const float2 point) -> float2 { return float2(chart_frame_shares(frame, point.x, point.y)); }

static inline auto coordinates(const chart_frame frame, const float2 values) -> float2 { return float2(chart_value_share(frame.across, values.x), chart_value_share(frame.up, values.y)); }

static inline auto shares_beside(const chart_frame frame, const float2 shares, const float2 point) -> float2 {
    const float whole = math_tau / metal::abs(frame.sweep);
    const float2 beside = shares_at(frame, point);
    return frame.layout == chart_layout_round ? float2(beside.x - whole * metal::rint((beside.x - shares.x) / whole), beside.y) : beside;
}

// --- [CONTOURS]

template <typename Contour>
static inline auto contoured(const Contour contour) {
    return [=](const auto x, const auto y) {
        const chart_contour held = contour(packed_float2(primal(x), primal(y)));
        return Shape_sample{chained(Dual<2>(held.distance, float2(held.slope)), x, y), held.width};
    };
}

static inline auto sector_bounds(const chart_sector sector, const float2 side, const float margin) -> float2 {
    const auto around = [&] {
        const float outer = sector.middle + sector.extent.y;
        const float2 end = sector.extent.x < M_PI_F ? float2(sector.end) : float2(-1.0F, 0.0F);
        const bool past = sector.extent.x > M_PI_2_F;
        const float2 low(past ? outer * end.x : metal::max(sector.middle - sector.extent.y, 0.0F) * end.x, -outer * (past ? 1.0F : end.y));
        return metal::mix(low - margin, float2(outer, -low.y) + margin, side);
    };
    return float2(sector.center) + rotation(float2(sector.heading)) * (sector.layout == chart_layout_round ? around() : (2.0F * side - 1.0F) * (float2(sector.extent) + margin));
}

static inline auto sector_contour(const chart_sector sector, const float2 point) -> Shape_contour {
    const chart_contour held = chart_sector_edge(sector, point.x, point.y);
    const bool opening = sector.layout == chart_layout_round && sector.extent.x >= M_PI_F && metal::distance(point, float2(sector.center)) < sector.middle;
    return {held.distance, float2(held.slope), held.width, opening ? 2.0F * (sector.middle - sector.extent.y) : INFINITY};
}

static inline auto sector_coverage(const chart_sector sector, const float2 point, const metal::float2x2 step) -> float {
    const auto boxed = [&] {
        const float2 at = point - float2(sector.center);
        const auto figure = contoured([&](const packed_float2 place) { return chart_sector_contour(sector, place); });
        return shape_coverage(figure, at, Shape_bounds::box(float2(sector.extent), chart_sector_rounding(sector, at.x, at.y)), step);
    };
    return sector.layout == chart_layout_round ? sector_contour(sector, point).turned(metal::transpose(step)).area() : boxed();
}

// --- [NUMBERS]

static inline auto two_sum(const float first, const float second) -> float2 {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const float sum = first + second;
    const float added = sum - first;
    return float2(sum, (first - (sum - added)) + (second - added));
}

MEANING("Sum of three parts, largest first, less the two of an origin, rounded once") static inline auto difference(const float3 parts, const float2 origin) -> float {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const float2 first = two_sum(parts.x, -origin.x);
    const float2 second = two_sum(first.x, parts.y);
    const float2 third = two_sum(second.x, -origin.y);
    return third.x + ((first.y + second.y) + (third.y + parts.z));
}

MEANING("Whole number times a power of 2, as three floats that hold all its bits") static inline auto whole_parts(const ulong magnitude, const float side, const int exponent = 0) -> float3 {
    constexpr uint width = 21U;
    constexpr ulong lower = (1UL << width) - 1UL;
    const float3 parts(float(magnitude >> (2U * width)), float((magnitude >> width) & lower), float(magnitude & lower));
    return side * metal::ldexp(parts, exponent + int3(2 * int(width), int(width), 0));
}

static inline auto whole_parts(const long number) -> float3 { return whole_parts(number < 0L ? 0UL - ulong(number) : ulong(number), number < 0L ? -1.0F : 1.0F); }

static inline auto double_parts(const uint low, const uint high) -> float3 {
    constexpr uint fraction = 20U;
    constexpr uint implied = 1U << fraction;
    constexpr int bias = 1023;
    const int exponent = int((high >> fraction) & 0x7FFU) - bias;
    const ulong digits = (ulong((high & (implied - 1U)) | implied) << 32U) | low;
    return exponent == -bias ? float3(0.0F) : exponent > bias ? float3(NAN) : whole_parts(digits, (high >> 31U) != 0U ? -1.0F : 1.0F, exponent - int(fraction) - 32);
}

// --- [ROWS]

MEANING("Number of a row as three parts, 0 in a constant column, not a number where it is missing") static inline auto column_parts(const chart_column column, const uint row) -> float3 {
    const uint ahead = column.capacity - column.first;
    const bool ring = column.capacity > 0U;
    const bool wraps = ring && row >= ahead;
    const uint at = wraps ? row - ahead : column.first + row;
    const bool held = (column.count == 0U || row < column.count) && (ring ? column.first < column.capacity && row < column.capacity : at >= row);
    const auto byte = [&](const uint offset) { return column.values[size_t(at) * column.stride + offset]; };
    const auto half_word = [&](const uint offset) { return as_type<ushort>(uchar2(byte(offset), byte(offset + 1U))); };
    const auto word = [&](const uint offset) { return as_type<uint>(ushort2(half_word(offset), half_word(offset + 2U))); };
    const auto loaded = [&]() -> float3 {
        switch (column.scalar) {
        case chart_scalar_constant:
            return float3(0.0F);
        case chart_scalar_row:
            return whole_parts(long(row));
        case chart_scalar_float16:
            return float3(float(as_type<half>(half_word(0U))), 0.0F, 0.0F);
        case chart_scalar_float32:
            return float3(as_type<float>(word(0U)), 0.0F, 0.0F);
        case chart_scalar_float64:
            return double_parts(word(0U), word(4U));
        case chart_scalar_int8:
            return float3(float(as_type<char>(byte(0U))), 0.0F, 0.0F);
        case chart_scalar_int16:
            return float3(float(as_type<short>(half_word(0U))), 0.0F, 0.0F);
        case chart_scalar_int32:
            return whole_parts(long(as_type<int>(word(0U))));
        case chart_scalar_int64:
            return whole_parts(as_type<long>(uint2(word(0U), word(4U))));
        case chart_scalar_uint8:
            return float3(float(byte(0U)), 0.0F, 0.0F);
        case chart_scalar_uint16:
            return float3(float(half_word(0U)), 0.0F, 0.0F);
        case chart_scalar_uint32:
            return whole_parts(long(word(0U)));
        case chart_scalar_uint64:
            return whole_parts(as_type<ulong>(uint2(word(0U), word(4U))), 1.0F);
        }
    };
    const bool backed = column.values != nullptr || column.scalar == chart_scalar_constant || column.scalar == chart_scalar_row;
    return backed && held && (column.present == nullptr || ((column.present[at >> 3U] >> (at & 7U)) & 1U) != 0U) ? loaded() : float3(NAN);
}

MEANING("Number a constant column states for each of its rows, or that of the parts less its origin") static inline auto column_value(const chart_column column, const float3 parts) -> float {
#pragma METAL fp math_mode(safe)
    return column.scalar == chart_scalar_constant ? column.number + parts.x : difference(parts, float2(column.origin));
}

static inline auto column_value(const chart_column column, const uint row) -> float { return column_value(column, column_parts(column, row)); }

static inline auto channel_colors(const chart_channel channel, const device field_knot* const knots) -> Value_colors {
    return {channel.scale, channel.ranks, {{channel.knots > 0U ? knots + channel.first : knots, channel.knots, 0U}, channel.blend, field_measure_value}};
}

static inline auto channel_answer(const chart_channel channel, const device field_knot* const knots, const uint row) -> float4 {
    return channel_colors(channel, knots).at(column_value(channel.column, row));
}

}

#endif
