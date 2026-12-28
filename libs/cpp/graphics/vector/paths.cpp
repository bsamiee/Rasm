#include "paths.h"

#include <simd/common.h>
#include <simd/geometry.h>
#include <simd/logic.h>
#include <simd/matrix.h>
#include <simd/matrix_types.h>
#include <simd/types.h>
#include <simd/vector_make.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <tuple>

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto extended(const vector_curve& curve) -> bool {
    const simd_float2 start = curve.start;
    const simd_float2 end = curve.end;
    return simd_any(start != end) || simd_any(start != simd_float2(curve.start_control)) || simd_any(end != simd_float2(curve.end_control));
}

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

struct Outline_pen {
    std::span<const packed_float2> points;
    std::span<const float> weights;
    vector_curve* _Nullable curves;
    vector_contour* _Nullable contours;
    vector_outline made{};
    vector_contour drawing{};
    simd_float2 start{};
    simd_float2 at{};
    bool placed{};
    bool resting{};

    auto lift(bool closed = false) -> void {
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

    auto follow(vector_verb verb) -> bool {
        const std::size_t taken = verb == vector_verb_close ? 0U : verb == vector_verb_cubic ? 3U : verb == vector_verb_quadratic || verb == vector_verb_conic ? 2U : 1U;
        const std::size_t weighed = verb == vector_verb_conic ? 1U : 0U;
        const bool given = taken <= points.size() && weighed <= weights.size()
                           && std::ranges::all_of(weights.first(std::min(weighed, weights.size())), [](float weight) static { return std::isfinite(weight) && weight > 0.0F; });
        const auto drawn = [&] {
            const auto own = points.first(taken);
            switch (verb) {
            case vector_verb_move:
                lift();
                start = at = own[0];
                placed = resting = true;
                return true;
            case vector_verb_line:
                draw(vector_line(at, own[0]));
                return true;
            case vector_verb_quadratic:
                draw(vector_quadratic(at, own[0], own[1]));
                return true;
            case vector_verb_cubic:
                draw(vector_cubic(at, own[0], own[1], own[2]));
                return true;
            case vector_verb_conic:
                draw(vector_conic(at, own[0], own[1], weights[0]));
                return true;
            case vector_verb_close:
                std::ranges::for_each(std::views::single(vector_line(at, start)) | std::views::filter([&](const vector_curve& seam) { return resting || extended(seam); }),
                    [&](const vector_curve& seam) { draw(seam); });
                lift(true);
                return true;
            }
            return false;
        };
        const bool followed = given && (placed || verb == vector_verb_move) && drawn();
        points = points.subspan(followed ? taken : 0U);
        weights = weights.subspan(followed ? weighed : 0U);
        return followed;
    }
};

}

vector_outline vector_paths_outline(const vector_paths paths, vector_curve* _Nullable const curves, vector_contour* _Nullable const contours, uint32_t* _Nullable const contours_before) noexcept {
    const auto verbs = std::views::counted(paths.verbs, static_cast<std::ptrdiff_t>(paths.verb_count));
    const auto numbered = std::views::counted(contours_before, contours_before != nullptr ? static_cast<std::ptrdiff_t>(paths.path_count) + 1 : 0);
    Outline_pen pen{
        .points = std::views::counted(paths.points, static_cast<std::ptrdiff_t>(paths.point_count)),
        .weights = std::views::counted(paths.weights, static_cast<std::ptrdiff_t>(paths.weight_count)),
        .curves = curves,
        .contours = contours,
    };
    std::size_t before{};
    const bool drawn = std::ranges::all_of(std::views::indices(paths.path_count), [&](std::size_t index) {
        const auto count = std::size_t{std::views::counted(paths.paths, static_cast<std::ptrdiff_t>(paths.path_count))[index].verb_count};
        const bool held = count <= verbs.size() - before;
        write(numbered, index, pen.made.contour_count);
        const bool sound = held && std::ranges::all_of(verbs.subspan(before, held ? count : 0U), [&](vector_verb verb) { return pen.follow(verb); });
        pen.lift();
        before += held ? count : 0U;
        return sound;
    });
    write(numbered, paths.path_count, pen.made.contour_count);
    return drawn && before == verbs.size() && pen.points.empty() && pen.weights.empty() ? pen.made : vector_outline{};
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
        const auto whole = std::ranges::fold_left(own, Walk{.distance = 0.0, .first = vector_none, .last = vector_none}, [&](const Walk& held, std::uint32_t at) {
            const bool drawn = extended(path[at]);
            measured[at - origin] = {.distance = static_cast<float>(held.distance), .whole = 0.0F, .contour = index, .previous = held.last, .next = vector_none};
            return Walk{.distance = held.distance + length(path[at], transform), .first = drawn && held.first == vector_none ? at : held.first, .last = drawn ? at : held.last};
        });
        const bool closed = contour.closed != 0U;
        std::ignore = std::ranges::fold_left(own | std::views::reverse, closed ? whole.first : uint32_t{vector_none}, [&](std::uint32_t next, std::uint32_t at) {
            auto& span = measured[at - origin];
            span.whole = static_cast<float>(whole.distance);
            span.previous = closed && span.previous == vector_none ? whole.last : span.previous;
            span.next = next;
            return extended(path[at]) ? at : next;
        });
    });
}
