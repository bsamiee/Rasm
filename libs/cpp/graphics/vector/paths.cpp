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
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "drawings.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/random/hash.h"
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
            return index == 0UZ || index + 1UZ == samples.size() ? 0.0F : std::remainder(bearing(current.place, after.place) - bearing(before.place, current.place), 2.0F * std::numbers::pi_v<float>);
        case vector_driver_values: {
            const auto value = current.values;
            const std::array lanes{value.x, value.y, value.z, value.w, value.x, 0.2126F * value.x + 0.7152F * value.y + 0.0722F * value.z};
            return lanes[control.lane == field_lane_each ? lane : static_cast<std::size_t>(control.lane)];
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
    std::reference_wrapper<const field_control> control;
    std::size_t lane;
    float from;
    float to;
    bool wraps;

    auto level(float share) const -> float {
        const auto value = std::lerp(from, to, share);
        return wraps ? std::remainder(value, 2.0F * std::numbers::pi_v<float>) : value;
    }

    auto crossings(std::vector<float>& places) const -> void {
        const auto knots = borrowed(control.get().response.knots.first, control.get().response.knots.count);
        const auto split = [&](float at, bool step) {
            const float part = std::is_neq(to <=> from) ? (at - from) / (to - from) : 0.0F;
            const std::array near{std::nextafter(part, 0.0F), part, std::nextafter(part, 1.0F)};
            const auto held = std::span{near}.subspan(step ? 0UZ : 1UZ, step ? 3UZ : 1UZ);
            places.append_range(held | std::views::filter([](float place) static { return place > 0.0F && place < 1.0F; }));
        };
        const auto seam = std::copysign(std::numbers::pi_v<float>, to);
        const auto crosses = wraps && std::abs(to) > std::numbers::pi_v<float>;
        std::ranges::for_each(std::views::repeat(seam, crosses ? 1 : 0), [&](float at) { split(at, true); });
        std::ranges::for_each(knots, [&](const field_knot& knot) {
            const bool step = control.get().response.blend == field_blend_step;
            split(knot.at, step);
            std::ranges::for_each(std::views::repeat(knot.at + 2.0F * seam, crosses ? 1 : 0), [&](float at) { split(at, step); });
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto at_station(vector_tip tip, float position, std::span<const Passage> controls, float share) -> vector_station {
    constexpr auto count = sizeof(vector_station) / sizeof(float);
    auto values = std::bit_cast<std::array<float, count>>(vector_station{.position = position, .left = 1.0F, .right = 1.0F, .tip = tip});
    std::array<bool, count> written{};
    std::ranges::for_each(controls, [&](const Passage& passage) {
        const auto& control = passage.control.get();
        const float level = passage.level(share);
        const auto answer = field_response_at(control.response, packed_float4{level, level, level, level});
        const std::array lanes{answer.x, answer.y, answer.z, answer.w};
        const auto at = control.offset / sizeof(float) + passage.lane;
        values[at] = written[at] ? lanes[passage.lane] * values[at] : lanes[passage.lane];
        written[at] = true;
    });
    return std::bit_cast<vector_station>(values);
}

// --- [OUTLINES]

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

template <typename Item>
auto write(std::span<Item> rows, std::size_t index, const Item& item) -> void {
    std::ranges::for_each(rows | std::views::drop(index) | std::views::take(1), [&](Item& row) { row = item; });
}

// --- [TYPES] ---------------------------------------------------------------------------

struct Verb_needs {
    std::size_t points;
    std::size_t weights;
    bool lifts;

    static auto of(vector_verb verb) -> std::optional<Verb_needs> {
        switch (verb) {
        case vector_verb_move:
            return Verb_needs{.points = 1U, .weights = 0U, .lifts = true};
        case vector_verb_line:
            return Verb_needs{.points = 1U, .weights = 0U, .lifts = false};
        case vector_verb_quadratic:
            return Verb_needs{.points = 2U, .weights = 0U, .lifts = false};
        case vector_verb_cubic:
            return Verb_needs{.points = 3U, .weights = 0U, .lifts = false};
        case vector_verb_conic:
            return Verb_needs{.points = 2U, .weights = 1U, .lifts = false};
        case vector_verb_close:
            return Verb_needs{.points = 0U, .weights = 0U, .lifts = true};
        }
        return std::nullopt;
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
    bool placed{};
    bool resting{};
    bool sound{true};

    auto lift(bool closed) -> void {
        const bool drawn = drawing.curve_count > 0U;
        drawing.closed = closed ? 1U : 0U;
        write(std::views::counted(contours, contours != nullptr && drawn ? made.contour_count + std::ptrdiff_t{1} : 0), made.contour_count, drawing);
        made.contour_count += drawn ? 1U : 0U;
        drawing = {.first_curve = made.curve_count, .curve_count = 0U, .closed = 0U};
        at = start;
        placed = closed;
        resting = false;
    }

    auto draw(const vector_curve& curve) -> void {
        write(std::views::counted(curves, curves != nullptr ? made.curve_count + std::ptrdiff_t{1} : 0), made.curve_count, curve);
        ++made.curve_count;
        ++drawing.curve_count;
        at = curve.end;
        resting = false;
    }

    auto curve(vector_verb verb) const -> std::optional<vector_curve> {
        switch (verb) {
        case vector_verb_move:
            return std::nullopt;
        case vector_verb_line:
            return line(at, points[0]);
        case vector_verb_quadratic:
            return conic(at, points[0], points[1]);
        case vector_verb_cubic:
            return cubic(at, points[0], points[1], points[2]);
        case vector_verb_conic:
            return conic(at, points[0], points[1], weights[0]);
        case vector_verb_close:
            return resting || !met(simd_double(at), simd_double(start)) ? std::optional{line(at, start)} : std::nullopt;
        }
        return std::nullopt;
    }

    auto follow(vector_verb verb) -> void {
        const auto needs = Verb_needs::of(verb).value_or(Verb_needs{.points = points.size() + 1U, .weights = 0U, .lifts = false});
        const bool moves = verb == vector_verb_move;
        sound = sound && (placed || moves) && needs.points <= points.size() && needs.weights <= weights.size()
                && std::ranges::all_of(weights.first(std::min(needs.weights, weights.size())), [](float weight) static { return std::isfinite(weight) && weight > 0.0F; });
        const auto drawn = sound ? curve(verb) : std::nullopt;
        std::ranges::for_each(std::views::repeat(drawn.value_or(vector_curve{}), drawn ? 1 : 0), [&](const vector_curve& next) { draw(next); });
        std::ranges::for_each(std::views::repeat(!moves, sound && needs.lifts ? 1 : 0), [&](bool closed) { lift(closed); });
        std::ranges::for_each(points.first(sound && moves ? 1U : 0U), [&](const packed_float2& place) {
            start = at = simd_float2(place);
            placed = resting = true;
        });
        points = points.subspan(sound ? needs.points : 0U);
        weights = weights.subspan(sound ? needs.weights : 0U);
    }
};

}

// --- [CONTROLS]

auto vector_load_width(vector_load tool, float load) noexcept -> float { return tool.hairline + (std::clamp(load, tool.range.x, tool.range.y) - tool.range.x) * tool.opening; }

auto vector_stroke_margin(vector_stroke stroke, packed_float2 viewport) noexcept -> float { return vector_length_in_pixels({.value = vector_stroke_reach(stroke), .unit = stroke.unit}, viewport); }

auto vector_stroke_excursion(float width, const vector_station* _Nullable stations, std::size_t count) noexcept -> float {
    return std::ranges::fold_left(borrowed(stations, count), 0.0F, [&](float held, const vector_station& row) {
        return std::max(held, std::abs(row.tip.offset) + 0.5F * width * std::max(row.left, row.right) + row.tip.bristles.y);
    });
}

auto vector_controls(vector_tip tip,
    const vector_pen_sample* _Nullable samples,
    std::size_t sample_count,
    const field_control* _Nullable controls,
    std::size_t control_count,
    vector_station* _Nullable stations) noexcept -> std::size_t {
    return graphics::scheduling::contain([&] -> std::expected<std::size_t, graphics::scheduling::Failure> {
        const std::array plain{vector_pen_sample{.pressure = 1.0F}, vector_pen_sample{.place = {1.0F, 0.0F}, .distance = 1.0F, .pressure = 1.0F}};
        const std::span<const vector_pen_sample> line = sample_count > 0UZ ? borrowed(samples, sample_count) : std::span<const vector_pen_sample>{plain};
        const Hand hand{.samples = line, .length = line.back().distance - line.front().distance, .seed = graphics::vector::seed_at(line.front().place)};
        const auto drivers = borrowed(controls, control_count);
        const auto segments = drivers.empty() ? 0UZ : std::max(line.size() - 1UZ, 1UZ);
        const auto curved = std::ranges::any_of(drivers, [&](const field_control& control) {
            const auto blend = control.response.blend;
            return (control.response.knots.count > 1U && blend != field_blend_linear && blend != field_blend_step) || std::ranges::any_of(drivers, [&](const field_control& other) {
                return &control != &other && control.offset >= other.offset && control.offset - other.offset < other.lanes * sizeof(float);
            });
        });
        const auto divisions = curved ? 8UZ : 1UZ;
        std::vector<float> places;
        std::vector<Passage> readings;
        readings.reserve(drivers.size());
        const auto append = [&](std::size_t first, std::size_t index) {
            const auto next = std::min(index + 1UZ, line.size() - 1UZ);
            places.assign({0.0F, 1.0F});
            readings.clear();
            std::ranges::for_each(drivers, [&](const field_control& control) {
                constexpr auto count = sizeof(vector_station) / sizeof(float);
                const auto first_lane = control.offset / sizeof(float);
                const auto lanes = first_lane > 0UZ && first_lane < count ? std::min({std::size_t{control.lanes}, 4UZ, count - first_lane}) : 0UZ;
                const auto angular = control.field == vector_driver_azimuth || control.field == vector_driver_roll || control.field == vector_driver_heading;
                std::ranges::for_each(std::views::indices(lanes), [&](std::size_t lane) {
                    const auto from = hand.reading(control, index, lane);
                    const auto to = hand.reading(control, next, lane);
                    const auto last = angular ? from + std::remainder(to - from, 2.0F * std::numbers::pi_v<float>) : to;
                    readings.emplace_back(control, lane, from, last, angular).crossings(places);
                });
            });
            std::ranges::sort(places);
            const auto repeated = std::ranges::unique(places);
            places.erase(repeated.begin(), repeated.end());
            const std::span<const float> stops{places};
            const auto count = (stops.size() - 1UZ) * divisions + (index + 1UZ == segments && line.size() > 1UZ ? 1UZ : 0UZ);
            const auto output = borrowed(stations, first + count);
            std::ranges::transform(std::views::indices(output.empty() ? 0UZ : count), output.last(std::min(output.size(), count)).begin(), [&](std::size_t at) {
                const auto start = at / divisions;
                const float part = std::lerp(stops[start], stops[std::min(start + 1UZ, stops.size() - 1UZ)], static_cast<float>(at % divisions) / static_cast<float>(divisions));
                const float distance = std::lerp(line[index].distance, line[next].distance, part);
                const float position = hand.length > 0.0F ? (distance - line.front().distance) / hand.length : 0.0F;
                return at_station(tip, position, readings, part);
            });

            return first + count;
        };
        return std::ranges::fold_left(std::views::indices(segments), 0UZ, append);
    }).value_or(0UZ);
}

// --- [OUTLINES]

vector_outline vector_paths_outline(const vector_paths paths, vector_curve* _Nullable const curves, vector_contour* _Nullable const contours, uint32_t* _Nullable const contours_before) noexcept {
    const auto listed = std::views::counted(paths.paths, static_cast<std::ptrdiff_t>(paths.path_count));
    const auto numbered = std::views::counted(contours_before, contours_before != nullptr ? static_cast<std::ptrdiff_t>(paths.path_count) + 1 : 0);
    auto verbs = std::views::counted(paths.verbs, static_cast<std::ptrdiff_t>(paths.verb_count));
    Outline_pen pen{
        .curves = curves,
        .contours = contours,
        .points = std::views::counted(paths.points, static_cast<std::ptrdiff_t>(paths.point_count)),
        .weights = std::views::counted(paths.weights, static_cast<std::ptrdiff_t>(paths.weight_count)),
    };
    std::ranges::for_each(std::views::indices(listed.size()), [&](std::size_t index) {
        const auto count = std::size_t{listed[index].verb_count};
        const auto own = verbs.first(std::min(count, verbs.size()));
        write(numbered, index, pen.made.contour_count);
        std::ranges::for_each(own, [&](vector_verb verb) { pen.follow(verb); });
        pen.lift(false);
        pen.sound = pen.sound && own.size() == count;
        verbs = verbs.subspan(own.size());
    });
    write(numbered, listed.size(), pen.made.contour_count);
    return pen.sound && verbs.empty() && pen.points.empty() && pen.weights.empty() ? pen.made : vector_outline{};
}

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
