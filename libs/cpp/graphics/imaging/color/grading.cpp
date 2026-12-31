#include "grading.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <numeric>
#include <ranges>
#include <span>

#include "data/parameters/vectors.h"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto least = 0.01F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Span {
    float bottom;
    float pivot;
    float steepest;
    float top;
};

struct Knot {
    float x;
    float slope;
    float y = 0.0F;
};

struct Curve {
    std::array<packed_float4, imaging_tone_table_width> texels{};

    auto forward() const -> bool { return static_cast<imaging_zone_curve>(texels[0].w) == imaging_zone_curve_forward; }

    auto knots() const -> std::span<const packed_float4> { return std::span{texels}.subspan(1UZ, static_cast<std::size_t>(texels[0].x)); }
};

struct Zone {
    std::array<Curve, 4> lanes{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto span_of(const imaging_grading_style style) -> Span {
    return style == imaging_grading_style_linear ? Span{.bottom = -5.5F, .pivot = 0.0F, .steepest = 6.5F, .top = 7.5F} : Span{.bottom = 0.0F, .pivot = 0.4F, .steepest = 1.0F, .top = 1.0F};
}

constexpr auto slope_of(const float value) -> float { return std::max(std::min(value, 2.0F - value), least); }

// --- [CURVES]

template <std::size_t Count>
auto curved(const imaging_zone_curve mode, std::array<Knot, Count> knots, const float anchor = 0.0F, const float gain = 1.0F, const packed_float4 tail = {}) -> Curve {
    static_assert(Count + 2UZ <= imaging_tone_table_width);
    const bool forward = mode == imaging_zone_curve_forward;
    std::partial_sum(knots.begin(), knots.end(), knots.begin(), [](const Knot before, const Knot next) {
        return Knot{.x = next.x, .slope = next.slope, .y = before.y + (0.5F * (before.slope + next.slope) * (next.x - before.x))};
    });
    Curve curve{{packed_float4{static_cast<float>(Count), forward ? 0.0F : anchor, forward ? 0.0F : gain, static_cast<float>(mode)}}};
    *std::ranges::transform(knots, std::next(curve.texels.begin()), [](const Knot knot) { return packed_float4{knot.x, knot.y, knot.slope, 0.0F}; }).out = tail;
    return curve;
}

auto eased(const imaging_zone_curve mode, const float low, const float high, const float low_slope, const float high_slope) -> Curve {
    return curved(
        mode, std::array{Knot{.x = low, .slope = low_slope, .y = low}, Knot{.x = std::midpoint(low, high), .slope = 2.0F - (0.5F * (low_slope + high_slope))}, Knot{.x = high, .slope = high_slope}});
}

auto value_at(const Curve& curve, const float at) -> float {
    const auto knots = curve.knots();
    const auto solved = [&] {
        const bool forward = curve.forward();
        const auto place = [&](const packed_float4 knot) { return forward ? knot.x : knot.y; };
        const auto after = static_cast<std::size_t>(std::ranges::distance(knots.begin(), std::ranges::find_if(knots, [&](const packed_float4 knot) { return place(knot) > at; })));
        const packed_float4 near = knots[std::max(after, 1UZ) - 1UZ];
        const packed_float4 far = knots[std::min(after, knots.size() - 1UZ)];
        const float curvature = far.x > near.x ? 0.5F * (far.z - near.z) / (far.x - near.x) : 0.0F;
        const float past = at - place(near);
        const float steepness = near.z + std::sqrt(std::max((near.z * near.z) + (4.0F * curvature * past), 0.0F));
        return forward ? near.y + (past * (near.z + (past * curvature))) : near.x + (steepness > 0.0F ? 2.0F * past / steepness : 0.0F);
    };
    return knots.empty() ? at : solved();
}

// --- [ZONES]

template <typename Make>
auto zoned(const imaging_tone_zone& zone, const Make make) -> Zone {
    const auto lane = [&](const float value) { return value < 1.0F || value > 1.0F ? make(value) : Curve{}; };
    return {.lanes = {lane(zone.red), lane(zone.green), lane(zone.blue), lane(zone.master)}};
}

auto shadows_of(const imaging_tone_zone& zone) -> Zone {
    return zoned(zone,
        [&](const float value) { return eased(value < 1.0F ? imaging_zone_curve_forward : imaging_zone_curve_inverse, zone.width, std::max(zone.start, zone.width + least), slope_of(value), 1.0F); });
}

auto highlights_of(const imaging_tone_zone& zone) -> Zone {
    return zoned(zone,
        [&](const float value) { return eased(value > 1.0F ? imaging_zone_curve_forward : imaging_zone_curve_inverse, std::min(zone.start, zone.width - least), zone.width, 1.0F, slope_of(value)); });
}

auto midtones_of(const imaging_tone_zone& zone, const Span span) -> Zone {
    const float width = std::min(std::max(zone.width, least), 0.95F * (span.top - span.bottom));
    const float center = std::clamp(zone.start, span.bottom + (0.51F * width), span.top - (0.51F * width));
    const float balance = (center - (0.25F * width) - span.bottom) / (span.top - center - (0.25F * width));
    return zoned(zone, [&](const float value) {
        const float lean = 0.9F * (std::clamp(value, least, 2.0F - least) - 1.0F);
        return curved(imaging_zone_curve_forward,
            std::array{
                Knot{.x = span.bottom, .slope = 1.0F, .y = span.bottom},
                Knot{.x = center - (0.5F * width), .slope = 1.0F + (0.4F * lean * std::min(1.0F, 1.0F / balance))},
                Knot{.x = center - (0.25F * width), .slope = 1.0F + lean},
                Knot{.x = center + (0.25F * width), .slope = 1.0F - lean},
                Knot{.x = center + (0.5F * width), .slope = 1.0F - (0.4F * lean * std::min(1.0F, balance))},
                Knot{.x = span.top, .slope = 1.0F}
            });
    });
}

auto whites_of(const imaging_tone_zone& zone, const Curve& highlights) -> Zone {
    const float low = value_at(highlights, zone.start);
    const float high = value_at(highlights, zone.start + std::max(zone.width, least));
    return zoned(zone, [&](const float value) {
        const float slope = slope_of(value);
        const std::array knots{Knot{.x = low, .slope = 1.0F, .y = low}, Knot{.x = high, .slope = slope}};
        const float gain = 0.5F * (1.0F + slope);
        const float quadratic = 0.5F * (1.0F - slope) / (slope * (least + ((1.0F - least) * slope)) * (high - low));
        const float linear = (1.0F / slope) - (2.0F * quadratic * high);
        const packed_float4 tail{high, quadratic, linear, ((high - low) / gain) + low - (high * (linear + (quadratic * high)))};
        return value < 1.0F ? curved(imaging_zone_curve_forward, knots) : curved(imaging_zone_curve_tailed, knots, low, gain, tail);
    });
}

auto blacks_of(const imaging_tone_zone& zone, const Curve& shadows) -> Zone {
    const float low = value_at(shadows, zone.start - std::max(zone.width, least));
    const float high = value_at(shadows, zone.start);
    return zoned(zone, [&](const float value) {
        const float slope = slope_of(value);
        const float gain = 0.5F * (1.0F + slope);
        return curved(value > 1.0F ? imaging_zone_curve_forward : imaging_zone_curve_inverse,
            std::array{Knot{.x = low, .slope = slope, .y = high - (gain * (high - low))}, Knot{.x = high, .slope = 1.0F}},
            high,
            gain);
    });
}

auto contrast_of(const float value, const Span span) -> Zone {
    const float steep = value > 1.0F ? 1.0F / (1.8125F - (0.8125F * std::min(value, 2.0F - least))) : 0.28125F + (0.71875F * std::max(value, least));
    const float near = 0.25F / steep;
    const float far = std::max((2.0F / (steep + 1.0F)) - near, 0.3F + (0.7F * near));
    const float end = (1.75F - (steep * far)) / (2.0F - near - far);
    const float below = span.pivot - span.bottom;
    const float above = span.steepest - span.pivot;
    return zoned({.red = 1.0F, .green = 1.0F, .blue = 1.0F, .master = value, .start = 0.0F, .width = 0.0F}, [&](const float) {
        return curved(imaging_zone_curve_forward,
            std::array{
                Knot{.x = span.pivot - (below * far), .slope = end, .y = span.pivot - (below * (1.0F - (end * (1.0F - far))))},
                Knot{.x = span.pivot - (below * near), .slope = steep},
                Knot{.x = span.pivot + (above * near), .slope = steep},
                Knot{.x = span.pivot + (above * far), .slope = end}
            });
    });
}

auto zones_of(const imaging_tone_zones& zones, const Span span) {
    const Zone highlights = highlights_of(zones.highlights);
    const Zone shadows = shadows_of(zones.shadows);
    return std::array{
        midtones_of(zones.midtones, span), highlights, whites_of(zones.whites, highlights.lanes.back()), shadows, blacks_of(zones.blacks, shadows.lanes.back()), contrast_of(zones.contrast, span)
    };
}

}

// --- [INTERFACE]

extern "C" auto imaging_tone_zones_table(const imaging_tone_zones zones, const imaging_grading_style style, packed_float4* const texels) noexcept -> std::uint32_t {
    const auto stated = zones_of(zones, span_of(style));
    const auto acts = [](const Zone& zone) { return std::ranges::any_of(zone.lanes, [](const Curve& curve) { return !curve.knots().empty(); }); };
    auto rows = stated | std::views::filter(acts) | std::views::transform(&Zone::lanes) | std::views::join | std::views::transform(&Curve::texels) | std::views::join;
    const auto written = static_cast<std::size_t>(std::ranges::distance(texels, std::ranges::copy(rows, texels).out));
    return static_cast<std::uint32_t>(written / (stated.front().lanes.size() * imaging_tone_table_width));
}

}

#pragma clang assume_nonnull end
