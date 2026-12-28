#include "paths.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <ranges>
#include <span>

#include "drawings.hxx"
#include "graphics/shading/vectors.h"
#include "paths.hxx"

namespace {

using graphics::vector::conic;
using graphics::vector::cubic;
using graphics::vector::Cubic;
using graphics::vector::line;
using graphics::vector::met;
using graphics::vector::Projective;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto extended(const vector_curve& curve) -> bool {
    const auto [start, leaving, arriving, end] = Cubic::of(curve).controls;
    return !met(start, end) || !met(start, leaving) || !met(end, arriving);
}

auto length(const vector_curve& curve, const Projective& space) -> double {
    constexpr auto parts = 8.0;
    const auto [start, leaving, arriving, end] = Cubic::of(curve).controls;
    const auto chord = end - start;
    const auto limit = 0x1p-20 * simd_length_squared(chord);
    const auto beside = [&](simd_double2 way) { return std::abs(chord.x * way.y - chord.y * way.x) <= limit; };
    const bool straight =
        limit > 0 && beside(leaving - start) && beside(arriving - start) && simd_dot(leaving - start, chord) >= 0 && simd_dot(end - arriving, chord) >= 0 && simd_dot(arriving - leaving, chord) >= 0;
    const auto drawn = Cubic::of(curve).placed(space);
    const auto bent = [&] {
        return std::ranges::fold_left(std::views::indices(static_cast<int>(parts)), 0.0, [&](double sum, int part) { return sum + drawn.length(part / parts, (part + 1) / parts); });
    };
    return straight ? simd_distance(drawn.controls.front(), drawn.controls.back()) : bent();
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
