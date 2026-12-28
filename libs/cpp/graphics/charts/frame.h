#pragma once

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/value_scale.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/signed_distance.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) chart_layout : uint32_t {
    chart_layout_rectangular,
    chart_layout_round MEANING("Across turns about a center and up runs outward from it")
} chart_layout;

typedef struct chart_frame {
    value_scale across;
    value_scale up;
    packed_float2 origin MEANING("Page point at the low end of both scales, or the center of a round frame");
    packed_float2 extent MEANING("Way on the page from there to the high ends, or the inner and outer radius of a round frame");
    float start PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction of the low end across in a round frame, turning from the right of the page to its bottom");
    float sweep PARAMETER(parameter_unit_radian, -6.2831855F, 6.2831855F, "Turn from there to the high end");
    chart_layout layout;
} chart_frame;

typedef struct chart_page {
    metal_packed_float4x4 clip MEANING("Page, right and down in pixels or any other unit, to clip space. A plane of a model stands the chart there");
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

static_assert(sizeof(chart_frame) == 100U && alignof(chart_frame) == 4U && __builtin_offsetof(chart_frame, origin) == 72U);
static_assert(sizeof(chart_page) == 76U && alignof(chart_page) == 4U);
static_assert(sizeof(chart_interval) == 16U && sizeof(chart_edge) == 32U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLACES]

MEANING("Page point at a share of each scale")

static inline packed_float2 chart_frame_point(const chart_frame frame, const float across, const float up) {
    const float angle = frame.start + frame.sweep * across;
    const float radius = frame.extent.x + (frame.extent.y - frame.extent.x) * up;
    const bool turning = frame.layout == chart_layout_round;
    const packed_float2 point = {frame.origin.x + (turning ? radius * SCALAR(cos)(angle) : frame.extent.x * across), frame.origin.y + (turning ? radius * SCALAR(sin)(angle) : frame.extent.y * up)};
    return point;
}

MEANING("Shares of the two scales under a point of the page")

static inline packed_float2 chart_frame_shares(const chart_frame frame, const float right, const float down) {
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

MEANING("Page point of a pair of values")

static inline packed_float2 chart_frame_place(const chart_frame frame, const float across, const float up) {
    return chart_frame_point(frame, value_scale_share(frame.across, across), value_scale_share(frame.up, up));
}

MEANING("Values under a point of the page")

static inline packed_float2 chart_frame_values(const chart_frame frame, const float right, const float down) {
    const packed_float2 shares = chart_frame_shares(frame, right, down);
    const packed_float2 values = {value_scale_value(frame.across, shares.x), value_scale_value(frame.up, shares.y)};
    return values;
}

#ifndef __METAL_VERSION__

MEANING("Page whose units are the pixels of a target")

static inline chart_page chart_page_flat(const float width, const float height, const shading_color_encoding encoding) {
    const chart_page page = {{{{2.0F / width, 0.0F, 0.0F, 0.0F}, {0.0F, -2.0F / height, 0.0F, 0.0F}, {0.0F, 0.0F, 1.0F, 0.0F}, {-1.0F, 1.0F, 0.0F, 1.0F}}}, {width, height}, encoding};
    return page;
}

#else
namespace charts {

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

    [[gnu::always_inline]] static auto of(const chart_frame frame, const chart_interval held, const chart_edge edge) -> Interval {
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
            const float middle = 0.5F * (radii.x + radii.y);
            const float turn = 0.5F * metal::abs(frame.sweep * (high.x - low.x));
            const float narrow = safe_div(half_least.x, middle);
            const float2 extent(metal::max(turn, narrow), metal::max(0.5F * metal::abs(radii.y - radii.x) - half_gap.y, half_least.y));
            const float2 heading = bearing(frame.start + 0.5F * frame.sweep * (low.x + high.x));
            const float4 corners = frame.sweep * (high.x - low.x) < 0.0F ? float4(edge.corners).yxwz : float4(edge.corners);
            return Interval{float2(frame.origin), heading, extent, middle, radii.y < radii.x ? corners.zwxy : corners, float2(turn > narrow ? half_gap.x : 0.0F, half_gap.y), true};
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
        const auto ring = [reach = extent.y, middle = middle](const auto x, const auto y) {
            const auto outward = length(x, y) - middle;
            return Shape_sample{abs(outward) - reach, 2.0F * reach, primal(outward) < 0.0F ? 2.0F * (middle - reach) : INFINITY};
        };
        const auto sector = [reach = extent.y, middle = middle, radius, open = gap.x + radius, edge = bearing(extent.x), width = 2.0F * metal::min(extent.y, middle * extent.x)](
                                const auto x, const auto y) {
            const auto along = abs(y) * edge.x - x * edge.y + open;
            const auto beyond = abs(length(x, y) - middle) - (reach - radius);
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

[[gnu::always_inline]] static inline auto shares_at(const chart_frame frame, const float2 point) -> float2 { return float2(chart_frame_shares(frame, point.x, point.y)); }

[[gnu::always_inline]] static inline auto shares_beside(const chart_frame frame, const float2 shares, const float2 point) -> float2 {
    const float whole = math_tau / metal::abs(frame.sweep);
    const float2 beside = shares_at(frame, point);
    return frame.layout == chart_layout_round ? float2(beside.x - whole * metal::rint((beside.x - shares.x) / whole), beside.y) : beside;
}

}
#endif
