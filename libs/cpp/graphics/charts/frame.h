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
#ifdef __METAL_VERSION__
    const device uchar* values;
    const device uchar* present;
#else
    uint64_t values MEANING("GPU address of the first number");
    uint64_t present MEANING("GPU address of one bit for each number, set where there is one, as Arrow keeps them. 0 where none is missing");
#endif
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
    chart_column across MEANING("Place of a point, or where an interval begins. It rises from row to row along a line, and is the number of the row for even samples");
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

// --- [ROLES]

typedef enum __attribute__((enum_extensibility(closed))) chart_ink_role : uint32_t {
    chart_ink_role_picture MEANING("Target the marks, bars or band are laid over"),
    chart_ink_role_knots MEANING("The field_knot rows of every channel, one after another. Not read where no channel has any"),
    chart_ink_role_shapes MEANING("A chart_shape for each shape the marks name"),
    chart_ink_role_bins MEANING("Bins of the lattice, by which marks thin out or give way. All marks keep their strength without them"),
    chart_ink_role_cushions MEANING("A chart_cushion for each bar. Bars lie flat without them"),
    chart_ink_role_buckets MEANING("A chart_bucket for each bucket of the series a band lies between, series after series"),
    chart_ink_role_atlas MEANING("Signed distances in texels from vector_multichannel_distance. Each drawn shape names its tile")
} chart_ink_role;

static_assert(sizeof(chart_frame) == 100U && alignof(chart_frame) == 4U && __builtin_offsetof(chart_frame, origin) == 72U);
static_assert(sizeof(chart_page) == 76U && alignof(chart_page) == 4U);
static_assert(sizeof(chart_interval) == 16U && sizeof(chart_edge) == 32U);
static_assert(sizeof(chart_column) == 48U && alignof(chart_column) == 8U);
static_assert(__builtin_offsetof(chart_column, origin) == 16U && __builtin_offsetof(chart_column, stride) == 28U);
static_assert(sizeof(chart_channel) == 104U && __builtin_offsetof(chart_channel, scale) == 56U && __builtin_offsetof(chart_channel, first) == 92U);
static_assert(sizeof(chart_rows) == 664U && alignof(chart_rows) == 8U && __builtin_offsetof(chart_rows, radius) == 240U && __builtin_offsetof(chart_rows, count) == 656U);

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
    const float turn = 6.2831855F;
    const float x = right - frame.origin.x;
    const float y = down - frame.origin.y;
    const float side = frame.sweep < 0.0F ? -1.0F : 1.0F;
    const float turned = side * (SCALAR(atan2)(y, x) - frame.start) / turn;
    const float whole = turn / SCALAR(fabs)(frame.sweep);
    const float ahead = (turned - SCALAR(floor)(turned)) * whole;
    const float around = ahead > 0.5F * (1.0F + whole) ? ahead - whole : ahead;
    const float outward = (SCALAR(sqrt)(x * x + y * y) - frame.extent.x) / (frame.extent.y - frame.extent.x);
    const bool turning = frame.layout == chart_layout_round;
    const packed_float2 shares = {turning ? around : x / frame.extent.x, turning ? outward : y / frame.extent.y};
    return shares;
}

MEANING("Page point of a pair of values") MEMBER(chart_frame, place(self:across:up:)) static inline packed_float2 chart_frame_place(const chart_frame frame, const float across, const float up) {
    return chart_frame_point(frame, shading_value_scale_share(frame.across, across), shading_value_scale_share(frame.up, up));
}

MEANING("Values under a point of the page") MEMBER(chart_frame, values(self:right:down:)) static inline packed_float2 chart_frame_values(const chart_frame frame, const float right, const float down) {
    const packed_float2 shares = chart_frame_shares(frame, right, down);
    const packed_float2 values = {shading_value_scale_value(frame.across, shares.x), shading_value_scale_value(frame.up, shares.y)};
    return values;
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

#else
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

struct Interval {
    float2 center;
    float2 heading;
    float2 extent;
    float middle;
    float4 corners;
    float2 gap;
    bool round;

    static auto of(const chart_frame& frame, const chart_interval held, const chart_edge edge) -> Interval {
        const float2 low(held.low);
        const float2 high(held.high);
        const float2 half_gap = 0.5F * float2(edge.gap);
        const float2 half_least = 0.5F * float2(edge.least);
        const auto flat = [&] {
            const float2 from = float2(frame.origin) + float2(frame.extent) * low;
            const float2 way = float2(frame.extent) * (high - low);
            return Interval{from + 0.5F * way, metal::select(float2(-1.0F), float2(1.0F), way >= 0.0F), metal::max(0.5F * metal::abs(way) - half_gap, half_least), 0.0F, edge.corners, half_gap, false};
        };
        const auto turned = [&] {
            const float2 radii = metal::mix(float2(frame.extent.x), float2(frame.extent.y), float2(low.y, high.y));
            const float ring = 0.5F * (radii.x + radii.y);
            const float turn = 0.5F * metal::abs(frame.sweep * (high.x - low.x));
            const float narrow = safe_div(half_least.x, ring);
            const float2 reach(metal::max(turn, narrow), metal::max(0.5F * metal::abs(radii.y - radii.x) - half_gap.y, half_least.y));
            const float2 toward = bearing(frame.start + 0.5F * frame.sweep * (low.x + high.x));
            const float4 ordered = frame.sweep * (high.x - low.x) < 0.0F ? float4(edge.corners).yxwz : float4(edge.corners);
            return Interval{float2(frame.origin), toward, reach, ring, radii.y < radii.x ? ordered.zwxy : ordered, float2(turn > narrow ? half_gap.x : 0.0F, half_gap.y), true};
        };
        return frame.layout == chart_layout_round ? turned() : flat();
    }

    auto local(const float2 point) const thread -> float2 {
        const float2 offset = point - center;
        return round ? float2(metal::dot(offset, heading), wedge(heading, offset)) : offset * heading;
    }

    auto page(const float2 at) const thread -> float2 { return center + (round ? rotation(heading) * at : at * heading); }

    auto bounds(const float2 side, const float margin) const thread -> float2 {
        const auto sector = [&] {
            const float outer = middle + extent.y;
            const float2 edge = bearing(metal::min(extent.x, M_PI_F));
            const bool past = extent.x > M_PI_2_F;
            const float2 low(past ? outer * edge.x : metal::max(middle - extent.y, 0.0F) * edge.x, -outer * (past ? 1.0F : edge.y));
            return metal::mix(low - margin, float2(outer, -low.y) + margin, side);
        };
        return page(round ? sector() : (2.0F * side - 1.0F) * (extent + margin));
    }

    auto rounding(const float2 at) const thread -> float {
        const float2 half_size = round ? float2(middle * extent.x, extent.y) : extent;
        const float2 side = round ? float2(at.y, metal::length(at) - middle) : at;
        return corner_extent(half_size, corners[uint(side.x > 0.0F) + 2U * uint(side.y > 0.0F)]);
    }

    auto contour(const float2 at) const thread -> Shape_contour {
        const float radius = rounding(at);
        const auto ring = [reach = extent.y, inner = middle](const auto x, const auto y) {
            const auto outward = length(x, y) - inner;
            return Shape_sample{abs(outward) - reach, 2.0F * reach, primal(outward) < 0.0F ? 2.0F * (inner - reach) : INFINITY};
        };
        const auto sector = [reach = extent.y, inner = middle, radius, open = gap.x + radius, edge = bearing(extent.x), width = 2.0F * metal::min(extent.y, middle * extent.x)](
                                const auto x, const auto y) {
            const auto along = abs(y) * edge.x - x * edge.y + open;
            const auto beyond = abs(length(x, y) - inner) - (reach - radius);
            return Shape_sample{corner_distance(along, beyond) - radius, width};
        };
        return !round ? Shape_contour::of(rounded_box(extent, radius), at) : extent.x < M_PI_F ? Shape_contour::of(sector, at) : Shape_contour::of(ring, at);
    }

    auto coverage(const float2 at, const metal::float2x2 step) const thread -> float {
        const float radius = rounding(at);
        return round ? contour(at).turned(metal::transpose(step)).area() : shape_coverage(rounded_box(extent, radius), at, Shape_bounds::box(extent, radius), step);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto shares_at(const chart_frame frame, const float2 point) -> float2 { return float2(chart_frame_shares(frame, point.x, point.y)); }

static inline auto shares_beside(const chart_frame frame, const float2 shares, const float2 point) -> float2 {
    const float whole = math_tau / metal::abs(frame.sweep);
    const float2 beside = shares_at(frame, point);
    return frame.layout == chart_layout_round ? float2(beside.x - whole * metal::rint((beside.x - shares.x) / whole), beside.y) : beside;
}

// --- [NUMBERS]

template <typename Integer>
static inline auto difference(const Integer number, const float2 origin) -> float {
#pragma METAL fp math_mode(safe)
    const float coarse = (float(number) - origin.x) - origin.y;
    const auto nearby = [&] {
        const float2 whole = metal::trunc(origin);
        const float2 fraction = origin - whole;
        const auto bits = [](const float value) {
            const float magnitude = metal::abs(value);
            const ulong residue = ulong(magnitude < 0x1p64F ? magnitude : metal::fmod(magnitude, 0x1p64F));
            return value < 0.0F ? 0UL - residue : residue;
        };
        const long offset = as_type<long>(ulong(number) - bits(whole.x) - bits(whole.y));
        return (float(offset) - fraction.x) - fraction.y;
    };
    return metal::any(origin != 0.0F) && metal::abs(coarse) < 0x1p62F ? nearby() : coarse;
}

static inline auto difference(const float number, const float2 origin) -> float {
#pragma METAL fp math_mode(safe)
    return (number - origin.x) - origin.y;
}

static inline auto double_difference(const ulong bits, const float2 origin) -> float {
#pragma METAL fp math_mode(safe)
    constexpr ulong fraction = 52UL;
    constexpr ulong lower = 29UL;
    constexpr ulong implied = 1UL << fraction;
    constexpr int bias = 1023;
    const int exponent = int((bits >> fraction) & 0x7FFUL) - bias;
    const ulong digits = (bits & (implied - 1UL)) | implied;
    const float side = (bits >> 63UL) != 0UL ? -1.0F : 1.0F;
    const float high = metal::ldexp(float(digits >> lower), exponent - int(fraction - lower));
    const float low = metal::ldexp(float(digits & ((1UL << lower) - 1UL)), exponent - int(fraction));
    const float number = (side * high - origin.x) + (side * low - origin.y);
    return exponent == -bias ? -origin.x - origin.y : exponent <= bias ? number : digits == implied ? side * INFINITY : NAN;
}

// --- [ROWS]

static inline auto column_value(const chart_column column, const uint row) -> float {
    const uint before_end = column.capacity - column.first;
    const uint at = column.capacity == 0U || row < before_end ? column.first + row : row - before_end;
    const float2 origin(column.origin);
    const auto read = [&]() -> float {
        const auto place = [&] { return column.values + size_t(at) * column.stride; };
        switch (column.scalar) {
        case chart_scalar_constant:
            return column.number;
        case chart_scalar_row:
            return difference(long(row), origin);
        case chart_scalar_float16:
            return difference(float(*reinterpret_cast<const device half*>(place())), origin);
        case chart_scalar_float32:
            return difference(*reinterpret_cast<const device float*>(place()), origin);
        case chart_scalar_float64:
            return double_difference(*reinterpret_cast<const device ulong*>(place()), origin);
        case chart_scalar_int8:
            return difference(long(*reinterpret_cast<const device char*>(place())), origin);
        case chart_scalar_int16:
            return difference(long(*reinterpret_cast<const device short*>(place())), origin);
        case chart_scalar_int32:
            return difference(long(*reinterpret_cast<const device int*>(place())), origin);
        case chart_scalar_int64:
            return difference(*reinterpret_cast<const device long*>(place()), origin);
        case chart_scalar_uint8:
            return difference(long(*place()), origin);
        case chart_scalar_uint16:
            return difference(long(*reinterpret_cast<const device ushort*>(place())), origin);
        case chart_scalar_uint32:
            return difference(long(*reinterpret_cast<const device uint*>(place())), origin);
        case chart_scalar_uint64:
            return difference(*reinterpret_cast<const device ulong*>(place()), origin);
        }
    };
    const bool stated = column.count == 0U || row < column.count;
    const auto held = [&] { return column.scalar <= chart_scalar_row || column.present == nullptr || ((column.present[at >> 3U] >> (at & 7U)) & 1U) != 0U; };
    return stated && held() ? read() : NAN;
}

static inline auto channel_colors(const chart_channel channel, const device field_knot* const knots) -> Value_colors {
    return {channel.scale, channel.ranks, {{knots + channel.first, channel.knots, 0U}, channel.blend, field_measure_value}};
}

static inline auto channel_answer(const chart_channel channel, const device field_knot* const knots, const uint row) -> float4 {
    return channel_colors(channel, knots).at(column_value(channel.column, row));
}

}
#endif
