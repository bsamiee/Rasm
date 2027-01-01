#include "paths.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

#include "drawings.hxx"
#include "paths.hxx"

namespace {

using data::outcomes::borrowed;
using graphics::vector::conic;
using graphics::vector::cubic;
using graphics::vector::Cubic;
using graphics::vector::line;
using graphics::vector::met;
using graphics::vector::Projective;

// --- [TYPES] ---------------------------------------------------------------------------

struct Hand {
    std::span<const vector_pen_sample> samples;
    float length;
    std::uint32_t seed;

    auto reading(const field_control& control, std::size_t index, std::size_t lane) const -> float {
        const auto& current = samples[index];
        const auto& before = samples[index == 0UZ ? 0UZ : index - 1UZ];
        const auto& after = samples[std::min(index + 1UZ, samples.size() - 1UZ)];
        const auto bearing = [](packed_float2 from, packed_float2 to) static { return std::atan2(to.y - from.y, to.x - from.x); };
        const auto draw = [&](std::uint32_t number) { return static_cast<float>(shading_seed_use(shading_seed_use(seed, control.row), number) >> 8U) * 0x1p-24F; };
        switch (static_cast<vector_driver>(control.field)) {
        case vector_driver_pressure:
            return current.pressure;
        case vector_driver_tilt:
            return std::numbers::pi_v<float> / 2.0F - current.altitude;
        case vector_driver_azimuth:
            return current.azimuth;
        case vector_driver_roll:
            return current.roll;
        case vector_driver_speed:
            return after.time > before.time ? (after.distance - before.distance) / (after.time - before.time) : 0.0F;
        case vector_driver_time:
            return current.time;
        case vector_driver_share:
            return length > 0.0F ? (current.distance - samples.front().distance) / length : 0.0F;
        case vector_driver_distance:
            return current.distance - samples.front().distance;
        case vector_driver_remaining:
            return samples.back().distance - current.distance;
        case vector_driver_heading:
            return bearing(before.place, after.place);
        case vector_driver_turn:
            return index == 0UZ || index + 1UZ == samples.size() ? 0.0F : std::remainder(bearing(current.place, after.place) - bearing(before.place, current.place), math_tau);
        case vector_driver_values: {
            const auto value = current.values;
            const std::array lanes{value.x, value.y, value.z, value.w};
            return control.lane == field_lane_luminance ? shading_luminance({.x = value.x, .y = value.y, .z = value.z})
                                                        : lanes[control.lane == field_lane_each ? lane : static_cast<std::size_t>(control.lane)];
        }
        case vector_driver_length:
            return length;
        case vector_driver_draw:
            return draw(0U);
        case vector_driver_noise:
            return draw(static_cast<std::uint32_t>(index) + 1U);
        }
        return 0.0F;
    }
};

struct Passage {
    static constexpr auto width = sizeof(vector_station) / sizeof(float);

    std::reference_wrapper<const field_control> control;
    std::size_t lane;
    bool wraps;
    bool multiplies;
    float sample;
    float from{};
    float to{};

    auto level(float share) const -> float {
        const auto value = std::lerp(from, to, share);
        return wraps ? std::remainder(value, math_tau) : value;
    }

    auto advance(const Hand& hand, std::size_t next, std::vector<float>& places) -> void {
        from = sample;
        sample = hand.reading(control.get(), next, lane);
        to = wraps ? from + std::remainder(sample - from, math_tau) : sample;
        const auto& response = control.get().response;
        const auto split = [&](float at, bool step) {
            const float part = std::is_neq(to <=> from) ? (at - from) / (to - from) : 0.0F;
            const std::array near{std::nextafter(part, 0.0F), part, std::nextafter(part, 1.0F)};
            const auto held = std::span{near}.subspan(step ? 0UZ : 1UZ, step ? 3UZ : 1UZ);
            places.append_range(held | std::views::filter([](float place) static { return place > 0.0F && place < 1.0F; }));
        };
        const auto seam = wraps && std::abs(to) > std::numbers::pi_v<float> ? std::optional{std::copysign(std::numbers::pi_v<float>, to)} : std::nullopt;
        std::ranges::for_each(seam, [&](float at) { split(at, true); });
        std::ranges::for_each(borrowed(response.knots), [&](const field_knot& knot) {
            const bool step = response.blend == field_blend_step;
            split(knot.at, step);
            std::ranges::for_each(seam, [&](float at) { split(knot.at + 2.0F * at, step); });
        });
    }
};

struct Outline_pen {
    vector_curve* _Nullable curves;
    vector_contour* _Nullable contours;
    simd_float2 start{};
    simd_float2 at{};
    std::span<const packed_float2> points;
    std::span<const float> weights;
    vector_outline made{};
    vector_contour drawing{};
    std::optional<vector_verb> previous{};

    auto trace(const vector_paths& paths, std::span<std::uint32_t> numbered = {}) -> bool {
        const auto listed = borrowed(paths.paths, paths.path_count);
        auto verbs = borrowed(paths.verbs, paths.verb_count);
        points = borrowed(paths.points, paths.point_count);
        weights = borrowed(paths.weights, paths.weight_count);
        std::ranges::fill(data::outcomes::at(numbered, 0UZ), 0U);
        const auto drawn = data::outcomes::each(std::views::indices(listed.size()), [&](std::size_t index) {
            const auto count = listed[index].verb_count;
            return data::outcomes::require(count <= verbs.size(), std::monostate{}).and_then([&] {
                const auto own = verbs.first(count);
                verbs = verbs.subspan(count);
                return data::outcomes::each(own, [&](vector_verb verb) { return follow(verb); }).transform([&] {
                    lift(false);
                    std::ranges::fill(data::outcomes::at(numbered, index + 1UZ), made.contour_count);
                });
            });
        });
        return drawn && verbs.empty() && points.empty() && weights.empty();
    }

    auto lift(bool closed) -> void {
        const bool drawn = drawing.curve_count > 0U;
        drawing.closed = closed ? 1U : 0U;
        std::ranges::fill(data::outcomes::at(borrowed(drawn ? contours : nullptr, made.contour_count + 1UZ), made.contour_count), drawing);
        made.contour_count += drawn ? 1U : 0U;
        drawing = {.first_curve = made.curve_count};
        at = start;
        previous.reset();
    }

    auto draw(const vector_curve& curve) -> void {
        std::ranges::fill(data::outcomes::at(borrowed(curves, made.curve_count + 1UZ), made.curve_count), curve);
        ++made.curve_count;
        ++drawing.curve_count;
        at = curve.end;
    }

    auto follow(vector_verb verb) -> std::expected<void, std::monostate> {
        const auto take = [&](std::size_t count, auto action) {
            return data::outcomes::require((previous || verb == vector_verb_move) && count <= points.size(), std::monostate{}).transform([&] {
                action();
                points = points.subspan(count);
                previous = verb;
            });
        };
        switch (verb) {
        case vector_verb_move:
            return take(1UZ, [&] {
                lift(false);
                start = at = simd_float2(points.front());
            });
        case vector_verb_line:
            return take(1UZ, [&] { draw(line(at, points.front())); });
        case vector_verb_quadratic:
            return take(2UZ, [&] { draw(conic(at, points[0], points[1])); });
        case vector_verb_cubic:
            return take(3UZ, [&] { draw(cubic(at, points[0], points[1], points[2])); });
        case vector_verb_conic:
            return data::outcomes::require(!weights.empty() && std::isfinite(weights.front()) && weights.front() > 0.0F, std::monostate{}).and_then([&] {
                return take(2UZ, [&] {
                    draw(conic(at, points[0], points[1], weights.front()));
                    weights = weights.subspan(1UZ);
                });
            });
        case vector_verb_close:
            return take(0UZ, [&] {
                const auto closing = previous == vector_verb_move || !met(simd_double(at), simd_double(start)) ? std::optional{line(at, start)} : std::nullopt;
                std::ranges::for_each(closing, [this](const vector_curve& curve) { draw(curve); });
                lift(true);
            });
        }
        return std::unexpected{std::monostate{}};
    }
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONTROLS]

namespace {

auto at_station(vector_tip tip, float position, std::span<const Passage> controls, float share) -> vector_station {
    auto values = std::bit_cast<std::array<float, Passage::width>>(vector_station{.position = position, .left = 1.0F, .right = 1.0F, .tip = tip});
    std::ranges::for_each(controls, [&](const Passage& passage) {
        const auto& control = passage.control.get();
        const float level = passage.level(share);
        const auto answer = field_response_at(control.response, packed_float4{level, level, level, level});
        const std::array lanes{answer.x, answer.y, answer.z, answer.w};
        const auto at = control.offset / sizeof(float) + passage.lane;
        values[at] = passage.multiplies ? lanes[passage.lane] * values[at] : lanes[passage.lane];
    });
    return std::bit_cast<vector_station>(values);
}

}

auto vector_load_width(vector_load tool, float load) noexcept -> float { return tool.hairline + (std::clamp(load, tool.range.x, std::max(tool.range.x, tool.range.y)) - tool.range.x) * tool.opening; }

auto vector_controls(vector_tip tip,
    const vector_pen_sample* _Nullable samples,
    std::size_t sample_count,
    const field_control* _Nullable controls,
    std::size_t control_count,
    vector_station* _Nullable stations) noexcept -> std::size_t {
    return graphics::scheduling::contain([&] -> std::expected<std::size_t, graphics::scheduling::Failure> {
        const std::array plain{vector_pen_sample{.pressure = 1.0F}, vector_pen_sample{.place = {1.0F, 0.0F}, .distance = 1.0F, .pressure = 1.0F}};
        const auto given = borrowed(samples, sample_count);
        const auto line = given.empty() ? std::span<const vector_pen_sample>{plain} : given;
        const Hand hand{.samples = line, .length = line.back().distance - line.front().distance, .seed = graphics::vector::seed_at(line.front().place)};
        const auto drivers = borrowed(controls, control_count);
        const auto segments = drivers.empty() ? 0UZ : std::max(line.size() - 1UZ, 1UZ);
        std::array<bool, Passage::width> written{};
        std::vector<Passage> readings;
        readings.reserve(drivers.size());
        std::ranges::for_each(drivers, [&](const field_control& control) {
            const auto first = control.offset / sizeof(float);
            const auto lanes = first > 0UZ && first < Passage::width ? std::min({std::size_t{control.lanes}, sizeof(packed_float4) / sizeof(float), Passage::width - first}) : 0UZ;
            const bool angular = control.field == vector_driver_azimuth || control.field == vector_driver_roll || control.field == vector_driver_heading;
            std::ranges::for_each(std::views::indices(lanes), [&](std::size_t lane) {
                readings.push_back({.control = control, .lane = lane, .wraps = angular, .multiplies = std::exchange(written[first + lane], true), .sample = hand.reading(control, 0UZ, lane)});
            });
        });
        const auto curved = [](const Passage& passage) static {
            const auto& response = passage.control.get().response;
            return passage.multiplies || (response.knots.count > 1U && response.blend != field_blend_linear && response.blend != field_blend_step);
        };
        const auto divisions = std::ranges::any_of(readings, curved) ? 8UZ : 1UZ;
        std::vector<float> places;
        std::size_t first{};
        std::ranges::for_each(std::views::indices(segments), [&](std::size_t index) {
            const auto next = std::min(index + 1UZ, line.size() - 1UZ);
            places.assign({0.0F, 1.0F});
            std::ranges::for_each(readings, [&](Passage& reading) { reading.advance(hand, next, places); });
            std::ranges::sort(places);
            const auto repeated = std::ranges::unique(places);
            places.erase(repeated.begin(), repeated.end());
            const auto count = (places.size() - 1UZ) * divisions + (index + 1UZ == segments && line.size() > 1UZ ? 1UZ : 0UZ);
            const auto output = borrowed(stations, first + count) | std::views::drop(static_cast<std::ptrdiff_t>(first));
            std::ranges::transform(std::views::indices(output.size()), output.begin(), [&](std::size_t at) {
                const auto start = at / divisions;
                const float part = std::lerp(places[start], places[std::min(start + 1UZ, places.size() - 1UZ)], static_cast<float>(at % divisions) / static_cast<float>(divisions));
                const float distance = std::lerp(line[index].distance, line[next].distance, part);
                const float position = hand.length > 0.0F ? (distance - line.front().distance) / hand.length : 0.0F;
                return at_station(tip, position, readings, part);
            });
            first += count;
        });
        return first;
    }).value_or(0UZ);
}

auto vector_stroke_excursion(float width, const vector_station* _Nullable stations, std::size_t count) noexcept -> float {
    return std::ranges::fold_left(borrowed(stations, count), 0.0F, [&](float held, const vector_station& row) {
        return std::max(held, std::abs(row.tip.offset) + 0.5F * width * std::max(row.left, row.right) + row.tip.bristles.y);
    });
}

auto vector_stroke_margin(vector_stroke stroke, packed_float2 viewport) noexcept -> float { return vector_length_in_pixels({.value = vector_stroke_reach(stroke), .unit = stroke.unit}, viewport); }

// --- [OUTLINES]

namespace {

auto readable(const vector_paths& paths) -> bool {
    return paths.path_count <= (paths.paths != nullptr ? +vector_none : 0U) && paths.verb_count <= (paths.verbs != nullptr ? +vector_none : 0U)
           && paths.point_count <= (paths.points != nullptr ? 3UZ * paths.verb_count : 0UZ) && paths.weight_count <= (paths.weights != nullptr ? paths.verb_count : 0UZ);
}

auto extended(const vector_curve& curve) -> bool {
    const auto& [start, leaving, arriving, end] = Cubic::of(curve).controls;
    return !met(start, end) || !met(start, leaving) || !met(end, arriving);
}

auto length(const vector_curve& curve, const Projective& space) -> double {
    const auto shape = Cubic::of(curve);
    const auto& [start, leaving, arriving, end] = shape.controls;
    const auto chord = end - start;
    const auto limit = 0x1p-20 * simd_length_squared(chord);
    const auto beside = [&](simd_double2 way) { return std::abs(chord.x * way.y - chord.y * way.x) <= limit; };
    const bool straight =
        limit > 0 && beside(leaving - start) && beside(arriving - start) && simd_dot(leaving - start, chord) >= 0 && simd_dot(end - arriving, chord) >= 0 && simd_dot(arriving - leaving, chord) >= 0;
    const auto drawn = shape.placed(space);
    return straight ? simd_distance(drawn.controls.front(), drawn.controls.back()) : drawn.length_to(1.0, 8);
}

}

vector_outline vector_paths_outline(const vector_paths paths, vector_curve* _Nullable const curves, vector_contour* _Nullable const contours, uint32_t* _Nullable const contours_before) noexcept {
    Outline_pen pen{.curves = curves, .contours = contours};
    return readable(paths) && pen.trace(paths, borrowed(contours_before, paths.path_count + 1UZ)) ? pen.made : vector_outline{};
}

auto graphics::vector::Outlined_paths::trace(const vector_paths& paths, float flatness) -> std::expected<Outlined_paths, scheduling_refusal> {
    const auto verbs = [](std::uint32_t count) static { return scheduling_refusal{.control = "paths.verbs", .value = static_cast<double>(count), .most = double{vector_curve_limit}}; };
    Outline_pen pen{};
    const auto needs = readable(paths) && pen.trace(paths) ? pen.made : vector_outline{.curve_count = vector_none};
    return scheduling::every(scheduling::kept_within(verbs(needs.curve_count)), scheduling::within("flatness", flatness, 0, scheduling::greatest_finite))
        .and_then([&] {
            const auto places = data::outcomes::borrowed(static_cast<const float*>(__builtin_assume_aligned(paths.points, alignof(float))), 2U * paths.point_count);
            return scheduling::finite("paths.points", places, 2U);
        })
        .and_then([&] {
            return data::outcomes::filled(Outlined_paths{paths, needs}, verbs(vector_none), [&](Outlined_paths& drawn) {
                return drawn.curves.empty() || Outline_pen{.curves = drawn.curves.data(), .contours = drawn.contours.data()}.trace(paths, drawn.before);
            });
        });
}

graphics::vector::Outlined_paths::Outlined_paths(const vector_paths& paths, vector_outline needs)
    : source{paths}, curves(needs.curve_count), contours(needs.contour_count), before(paths.path_count + 1UZ) {}

auto graphics::vector::measure(std::span<const vector_curve> curves, std::span<const vector_contour> contours, std::uint32_t first, const Projective& space, std::span<vector_span> spans) -> void {
    struct Walk {
        double distance;
        std::uint32_t first;
        std::uint32_t last;
    };

    const auto origin = first < contours.size() ? contours[first].first_curve : 0U;
    std::ranges::for_each(std::views::iota(first, static_cast<std::uint32_t>(contours.size())), [&](std::uint32_t index) {
        const auto& contour = contours[index];
        const auto own = std::views::iota(contour.first_curve, contour.first_curve + contour.curve_count);
        const bool closed = contour.closed != 0U;
        Walk whole{.distance = 0, .first = vector_none, .last = vector_none};
        std::ranges::for_each(own, [&](std::uint32_t at) {
            const bool drawn = extended(curves[at]);
            spans[at - origin] = {.distance = static_cast<float>(whole.distance), .whole = 0.0F, .contour = index, .previous = whole.last, .next = vector_none};
            whole = {.distance = whole.distance + length(curves[at], space), .first = drawn && whole.first == vector_none ? at : whole.first, .last = drawn ? at : whole.last};
        });
        auto next = closed ? whole.first : std::uint32_t{vector_none};
        std::ranges::for_each(own | std::views::reverse, [&](std::uint32_t at) {
            auto& span = spans[at - origin];
            span.whole = static_cast<float>(whole.distance);
            span.previous = closed && span.previous == vector_none ? whole.last : span.previous;
            span.next = next;
            next = extended(curves[at]) ? at : next;
        });
    });
}
