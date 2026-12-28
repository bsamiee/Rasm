#include "paths.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <ranges>
#include <span>

#include "graphics/shading/vectors.h"
#include "ribbons.h"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto position(const vector_joint& joint) -> simd_float3 { return simd_make_float3(joint.position.x, joint.position.y, joint.position.z); }

auto met(simd_float2 one, simd_float2 other) -> bool { return std::is_eq(one.x <=> other.x) && std::is_eq(one.y <=> other.y); }

auto extended(const vector_curve& curve) -> bool { return !met(curve.start, curve.end) || !met(curve.start, curve.start_control) || !met(curve.end, curve.end_control); }

auto straight(const vector_curve& curve) -> bool {
    const simd_float2 start = curve.start;
    const simd_float2 chord = simd_float2(curve.end) - start;
    const simd_float2 leaving = simd_float2(curve.start_control) - start;
    const simd_float2 arriving = simd_float2(curve.end_control) - start;
    const float limit = 0x1p-20F * simd_length_squared(chord);
    const auto beside = [&](simd_float2 way) { return __builtin_fabsf(chord.x * way.y - chord.y * way.x) <= limit; };
    return limit > 0.0F && beside(leaving) && beside(arriving) && simd_dot(leaving, chord) >= 0.0F && simd_dot(chord - arriving, chord) >= 0.0F && simd_dot(arriving - leaving, chord) >= 0.0F;
}

auto placed(simd_float2 at, const simd_float3x3& matrix) -> simd_float3 {
    const simd_float3 depths{matrix.columns[0].z, matrix.columns[1].z, matrix.columns[2].z};
    const float steepness = simd_length_squared(depths.xy);
    const float missing = 0x1p-12F * simd_length(depths) - simd_dot(depths, simd_make_float3(at, 1.0F));
    const simd_float2 ahead = missing > 0.0F && steepness > 0.0F ? at + depths.xy * (missing / steepness) : at;
    return simd_mul(matrix, simd_make_float3(ahead, 1.0F));
}

auto length(const vector_curve& curve, const simd_float3x3& matrix) -> double {
    const std::array<simd_float3, 4> controls{
        placed(curve.start, matrix), curve.weight * placed(curve.start_control, matrix), curve.weight * placed(curve.end_control, matrix), placed(curve.end, matrix)
    };
    const auto& [start, start_control, end_control, end] = controls;
    const auto bent = [&] {
        constexpr simd_float8 middles{0.5F, 1.5F, 2.5F, 3.5F, 4.5F, 5.5F, 6.5F, 7.5F};
        constexpr std::array<simd_float2, 4> nodes{{{-0.8611363116F, 0.3478548451F}, {-0.3399810436F, 0.6521451549F}, {0.3399810436F, 0.6521451549F}, {0.8611363116F, 0.3478548451F}}};
        const auto speeds = [&](float node) {
            const simd_float8 t = 0.125F * (middles + 0.5F * node);
            const simd_float8 s = 1.0F - t;
            const auto place = [&](int lane) -> simd_float8 { return s * s * (s * start[lane] + 3.0F * t * start_control[lane]) + t * t * (3.0F * s * end_control[lane] + t * end[lane]); };
            const auto rate = [&](int lane) -> simd_float8 {
                return 3.0F * (s * s * (start_control[lane] - start[lane]) + 2.0F * s * t * (end_control[lane] - start_control[lane]) + t * t * (end[lane] - end_control[lane]));
            };
            const simd_float8 depth = place(2);
            const simd_float8 receding = rate(2) / depth;
            const simd_float8 x = (rate(0) - place(0) * receding) / depth;
            const simd_float8 y = (rate(1) - place(1) * receding) / depth;
            return simd_reduce_add(__builtin_elementwise_sqrt(x * x + y * y));
        };
        return 0.0625F * std::ranges::fold_left(nodes, 0.0F, [&](float sum, simd_float2 node) { return sum + node.y * speeds(node.x); });
    };
    return static_cast<double>(straight(curve) ? simd_distance(start.xy / start.z, end.xy / end.z) : bent());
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
            return vector_line(at, points[0]);
        case vector_verb_quadratic:
            return vector_quadratic(at, points[0], points[1]);
        case vector_verb_cubic:
            return vector_cubic(at, points[0], points[1], points[2]);
        case vector_verb_conic:
            return vector_conic(at, points[0], points[1], weights[0]);
        case vector_verb_close:
            return resting || !met(at, start) ? std::optional{vector_line(at, start)} : std::nullopt;
        }
        return std::nullopt;
    }

    auto follow(vector_verb verb) -> void {
        const auto needs = Verb_needs::of(verb).value_or(Verb_needs{.points = points.size() + 1U, .weights = 0U, .lifts = false});
        const bool moves = verb == vector_verb_move;
        sound = sound && (placed || moves) && needs.points <= points.size() && needs.weights <= weights.size()
                && std::ranges::all_of(weights.first(std::min(needs.weights, weights.size())), [](float weight) static { return std::isfinite(weight) && weight > 0.0F; });
        std::ranges::for_each(sound ? curve(verb) : std::nullopt, [&](const vector_curve& drawn) { draw(drawn); });
        std::ranges::for_each(sound && needs.lifts ? std::optional{!moves} : std::nullopt, [&](bool closed) { lift(closed); });
        std::ranges::for_each(sound && moves ? std::optional{simd_float2(points[0])} : std::nullopt, [&](simd_float2 place) {
            start = at = place;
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

void vector_paths_measure(const vector_curve* _Nullable const curves,
    const uint32_t curve_count,
    const vector_contour* _Nullable const contours,
    const uint32_t contour_count,
    const uint32_t first_contour,
    const simd_float3x3 transform,
    vector_span* _Nullable const spans) noexcept {
    struct Walk {
        double distance;
        std::uint32_t first;
        std::uint32_t last;
    };

    const auto path = std::views::counted(curves, std::ptrdiff_t{curve_count});
    const auto named = std::views::counted(contours, std::ptrdiff_t{contour_count});
    const auto first = std::min(first_contour, contour_count);
    const auto origin = first < contour_count ? named[first].first_curve : 0U;
    const auto count = first < contour_count ? named.back().first_curve + named.back().curve_count - origin : 0U;
    const auto measured = std::views::counted(spans, std::ptrdiff_t{count});
    std::ranges::for_each(std::views::iota(first, contour_count), [&](std::uint32_t index) {
        const auto& contour = named[index];
        const auto own = std::views::iota(contour.first_curve, contour.first_curve + contour.curve_count);
        const bool closed = contour.closed != 0U;
        Walk whole{.distance = 0.0, .first = vector_none, .last = vector_none};
        std::ranges::for_each(own, [&](std::uint32_t at) {
            const bool drawn = extended(path[at]);
            measured[at - origin] = {.distance = static_cast<float>(whole.distance), .whole = 0.0F, .contour = index, .previous = whole.last, .next = vector_none};
            whole = {.distance = whole.distance + length(path[at], transform), .first = drawn && whole.first == vector_none ? at : whole.first, .last = drawn ? at : whole.last};
        });
        auto next = closed ? whole.first : uint32_t{vector_none};
        std::ranges::for_each(own | std::views::reverse, [&](std::uint32_t at) {
            auto& span = measured[at - origin];
            span.whole = static_cast<float>(whole.distance);
            span.previous = closed && span.previous == vector_none ? whole.last : span.previous;
            span.next = next;
            next = extended(path[at]) ? at : next;
        });
    });
}

void vector_ribbons_measure(
    const vector_joint* _Nullable const joints, const uint32_t joint_count, const vector_ribbon_path* _Nullable const paths, const uint32_t path_count, float* _Nullable const distances) noexcept {
    const auto placed = std::views::counted(joints, std::ptrdiff_t{joint_count});
    const auto measured = std::views::counted(distances, std::ptrdiff_t{joint_count});
    std::ranges::for_each(std::views::counted(paths, std::ptrdiff_t{path_count}), [&](const vector_ribbon_path& path) {
        double distance = 0.0;
        std::ranges::for_each(std::views::iota(path.first_joint, path.first_joint + path.joint_count), [&](std::uint32_t at) {
            const auto before = at > path.first_joint ? at - 1U : at;
            distance += static_cast<double>(simd_distance(position(placed[at]), position(placed[before])));
            measured[at] = static_cast<float>(distance);
        });
    });
}
