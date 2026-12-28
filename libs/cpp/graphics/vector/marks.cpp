#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <span>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/plan.hxx"
#include "paths.h"
#include "paths.hxx"

#pragma clang assume_nonnull begin

namespace graphics::vector {
namespace {

struct Course {
    Measured_contour line;
    double start;

    auto length() const -> double { return line.closed ? line.whole() : line.whole() * (1 - start); }

    auto point(double share) const -> simd_double2 {
        const auto along = start * line.whole() + length() * share;
        return wide(line.at(line.closed && along >= line.whole() ? along - line.whole() : along, 0U).place);
    }

    auto knots() const -> std::vector<double> {
        return line.distances | std::views::transform([&](double along) {
            const auto distance = along - start * line.whole();
            return (line.closed && distance < 0 ? line.whole() + distance : distance) / length();
        }) | std::views::filter([](double value) static {
            return value > 0 && value < 1;
        }) | std::ranges::to<std::vector>();
    }
};

struct Paired {
    std::vector<simd_double2> from;
    std::vector<simd_double2> to;
    bool closed;

    auto draw(Path_record& made, double share) const -> void {
        const auto points = std::views::zip_transform([&](simd_double2 a, simd_double2 b) { return packed(a + (b - a) * share); }, from, to) | std::ranges::to<std::vector>();
        made.polyline(points, closed);
    }
};

auto matched(const Course& a, const Course& b, float spacing) -> Paired {
    const auto length = std::max(a.length(), b.length());
    const auto closed = a.line.closed && b.line.closed;
    const auto count = static_cast<std::size_t>(std::clamp(std::ceil(length / double{spacing}), 1.0, double{vector_curve_limit}));
    auto shares = std::views::indices(count + (closed ? 0UZ : 1UZ))
                  | std::views::transform([&](std::size_t at) { return static_cast<double>(at) / static_cast<double>(count); })
                  | std::ranges::to<std::vector>();
    shares.append_range(a.knots());
    shares.append_range(b.knots());
    std::ranges::sort(shares);
    shares.erase(std::ranges::unique(shares, [](double x, double y) static { return y - x <= 0x1p-30; }).begin(), shares.end());
    const auto sample = [&](const Course& course) { return shares | std::views::transform([&](double share) { return course.point(share); }) | std::ranges::to<std::vector>(); };
    return {.from = sample(a), .to = sample(b), .closed = closed};
}

auto blended(const vector_paths& from, const vector_paths& to, vector_path_blend blend) -> std::expected<Path_record, scheduling_refusal> {
    const auto first = outlined(from);
    const auto last = outlined(to);
    const auto courses =
        std::views::zip_transform(
            [&](const vector_contour& a, const vector_contour& b) { return std::pair{Course{.line = {first, a}, .start = blend.starts.x}, Course{.line = {last, b}, .start = blend.starts.y}}; },
            first.contours,
            last.contours)
        | std::ranges::to<std::vector>();
    const auto size = std::ranges::fold_left(courses, 0.0, [&](double sum, const auto& pair) {
        return sum + std::ceil(std::max(pair.first.length(), pair.second.length()) / double{blend.spacing}) + static_cast<double>(pair.first.line.curves.size() + pair.second.line.curves.size()) + 2;
    });
    return scheduling::every(scheduling::within("contours", last.contours.size(), first.contours.size(), first.contours.size()),
        scheduling::within("spacing", blend.spacing, scheduling::least_normal, scheduling::greatest_finite),
        scheduling::within("exponent", blend.exponent, scheduling::least_normal, scheduling::greatest_finite),
        scheduling::within("start", blend.starts.x, 0, 1),
        scheduling::within("start", blend.starts.y, 0, 1),
        scheduling::within("steps", double{blend.steps} * std::max(size, 1.0), 0, vector_curve_limit))
        .transform([&] {
            const auto pairs = courses | std::views::filter([](const auto& pair) static { return pair.first.length() > 0 && pair.second.length() > 0; }) | std::views::transform([&](const auto& pair) {
                return matched(pair.first, pair.second, blend.spacing);
            }) | std::ranges::to<std::vector>();
            Path_record made{};
            std::ranges::for_each(std::views::indices(blend.steps), [&](std::uint32_t step) {
                const auto before = made.verbs.size();
                const auto share = std::pow((step + 1.0) / (blend.steps + 1.0), double{blend.exponent});
                std::ranges::for_each(pairs, [&](const Paired& pair) { pair.draw(made, share); });
                made.finish(before, step);
            });
            return made;
        });
}

}

// --- [INTERFACE]

extern "C" auto vector_paths_blend(const vector_paths* from, const vector_paths* to, vector_path_blend blend, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return blended(*from, *to, blend); }, storage, size, refusal);
}

}

#pragma clang assume_nonnull end

auto vector_marks(vector_paths paths, vector_pattern pattern, vector_mark* _Nullable marks) noexcept -> std::size_t try {
    const auto outlines = graphics::vector::outlined(paths);
    const auto draw = [&](std::size_t first, std::size_t index) {
        const graphics::vector::Measured_contour line{outlines, outlines.contours[index]};
        const double intervals = pattern.spacing > 0 && line.whole() > 0 ? line.whole() / double{pattern.spacing} : 0;
        const auto count = intervals > 0 ? static_cast<std::size_t>(std::min(line.closed ? std::ceil(intervals) : std::floor(intervals) + 1, double{vector_curve_limit})) : 0UZ;
        const auto output = data::outcomes::borrowed(marks, first + count);
        const auto rows = output.last(std::min(count, output.size()));
        std::ranges::transform(
            std::views::indices(rows.size()), rows.begin(), [&](std::size_t at) { return line.at(static_cast<double>(at) * double{pattern.spacing}, static_cast<std::uint32_t>(index)); });
        return first + count;
    };
    return std::ranges::fold_left(std::views::indices(outlines.contours.size()), 0UZ, draw);
} catch (...) {
    return 0UZ;
}
