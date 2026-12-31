#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/numerics/iteration.h"

#include "paths.h"
#include "paths.hxx"

#pragma clang assume_nonnull begin

namespace graphics::vector {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Distance_map {
    std::span<const packed_float4> pixels;
    std::size_t width;
    Projective frame;
    double gap;

    auto outside(simd_double2 place) const -> bool {
        const auto cell = frame.seen(place).xy() - 0.5;
        const auto column = [&](double x, std::size_t count) { return std::clamp(x, 0.0, static_cast<double>(count - 1UZ)); };
        const auto x = column(cell.x, width);
        const auto y = column(cell.y, pixels.size() / width);
        const auto left = static_cast<std::size_t>(x);
        const auto top = static_cast<std::size_t>(y);
        const auto row = [&](std::size_t index) {
            const auto line = pixels.subspan(index * width, width);
            return std::lerp(double{line[left].x}, double{line[std::min(left + 1UZ, width - 1UZ)].x}, x - static_cast<double>(left));
        };
        return std::lerp(row(top), row(std::min(top + 1UZ, pixels.size() / width - 1UZ)), y - static_cast<double>(top)) >= gap;
    }

    auto cut(Path_record& made, const Measured_contour& line) const -> void {
        const auto scale = simd_length(frame.across.xy()) + simd_length(frame.down.xy());
        const auto count = static_cast<std::size_t>(std::clamp(std::ceil(2 * scale * line.whole()), 1.0, double{vector_curve_limit}));
        const auto clear = [&](double along) { return outside(line.point(along)); };
        const auto distance = [&](std::size_t at) { return line.whole() * (static_cast<double>(at) / static_cast<double>(count)); };
        std::vector<double> samples;
        samples.reserve(count + line.distances.size());
        std::ranges::merge(line.distances, std::views::iota(1UZ, count) | std::views::transform(distance), std::back_inserter(samples));
        const auto sides = samples | std::views::transform(clear) | std::ranges::to<std::vector<std::uint8_t>>();
        const bool starts = sides.front() != 0U;
        auto ends = std::views::iota(1UZ, samples.size()) | std::views::filter([&](std::size_t index) { return sides[index - 1UZ] != sides[index]; }) | std::views::transform([&](std::size_t index) {
            return shading::bisected<16>(shading::Bisection{.before = samples[index - 1UZ], .after = samples[index]}, [&](double middle) {
                return clear(middle) == (sides[index - 1UZ] != 0U);
            }).middle();
        }) | std::ranges::to<std::vector>();
        const bool closed = line.closed && ends.empty();
        const bool joined = starts && line.closed && !ends.empty();
        ends.insert(ends.begin(), starts && !joined ? 1UZ : 0UZ, 0.0);
        ends.append_range(std::views::repeat(line.whole(), sides.back() != 0U && !joined ? 1 : 0));
        std::ranges::for_each(std::views::indices(ends.size() / 2UZ), [&](std::size_t run) {
            const auto index = 2UZ * run + std::size_t{joined};
            const auto from = ends[index];
            const auto to = ends[(index + 1UZ) % ends.size()];
            const auto before = made.verbs.size();
            const auto place = packed(line.point(from));
            made.verbs.push_back(vector_verb_move);
            made.points.push_back(place);
            line.append(made, from, from > to ? line.whole() : to);
            std::ranges::for_each(std::views::repeat(to, from > to ? 1 : 0), [&](double end) { line.append(made, 0, end); });
            made.verbs.append_range(std::views::repeat(vector_verb_close, closed ? 1 : 0));
            made.finish(before, seed_at(place));
        });
    }
};

struct Course {
    Measured_contour line;
    double start;

    auto length() const -> double { return line.closed ? line.whole() : line.whole() * (1 - start); }

    auto point(double share) const -> simd_double2 {
        const auto along = start * line.whole() + length() * share;
        return line.point(line.closed && along >= line.whole() ? along - line.whole() : along);
    }

    auto knots() const -> std::vector<double> {
        return line.distances | std::views::transform([&](double along) {
            const auto distance = along - start * line.whole();
            return length() > 0 ? (line.closed && distance < 0 ? line.whole() + distance : distance) / length() : 0.0;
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
        made.polyline(std::views::zip_transform([share](simd_double2 start, simd_double2 end) { return packed(start + (end - start) * share); }, from, to), closed);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto matched(const Course& first, const Course& last, float spacing) -> Paired {
    const auto length = std::max(first.length(), last.length());
    const auto closed = first.line.closed && last.line.closed;
    const auto count = static_cast<std::size_t>(std::clamp(std::ceil(length / double{spacing}), 1.0, double{vector_curve_limit}));
    auto shares = std::views::indices(count + (closed ? 0UZ : 1UZ))
                  | std::views::transform([&](std::size_t at) { return static_cast<double>(at) / static_cast<double>(count); })
                  | std::ranges::to<std::vector>();
    shares.append_range(first.knots());
    shares.append_range(last.knots());
    std::ranges::sort(shares);
    shares.erase(std::ranges::unique(shares, [](double x, double y) static { return y - x <= 0x1p-30; }).begin(), shares.end());
    const auto sample = [&](const Course& course) { return shares | std::views::transform([&](double share) { return course.point(share); }) | std::ranges::to<std::vector>(); };
    return {.from = sample(first), .to = sample(last), .closed = closed};
}

auto blended(const Outlined_paths& first, const Outlined_paths& last, vector_path_blend blend) -> std::expected<Path_record, scheduling_refusal> {
    const auto courses = std::views::zip_transform(
                             [&](const vector_contour& source, const vector_contour& target) {
                                 return std::pair{Course{.line = {first, source}, .start = double{blend.starts.x}}, Course{.line = {last, target}, .start = double{blend.starts.y}}};
                             },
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
        scheduling::within("steps", static_cast<double>(blend.steps) * std::max(size, 1.0), 0, vector_curve_limit))
        .transform([&] {
            const auto pairs =
                courses
                | std::views::filter([](const auto& pair) static { return pair.first.line.whole() > 0 && pair.second.line.whole() > 0 && (pair.first.length() > 0 || pair.second.length() > 0); })
                | std::views::transform([&](const auto& pair) { return matched(pair.first, pair.second, blend.spacing); })
                | std::ranges::to<std::vector>();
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

extern "C" auto vector_paths_clear(const vector_paths* paths, vector_clearance clearance, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept -> std::size_t {
    const Distance_map map{.pixels = data::outcomes::borrowed(clearance.pixels, clearance.count), .width = clearance.width, .frame = Projective::of(clearance.frame), .gap = double{clearance.gap}};
    const auto cleared = [&](const Outlined_paths& drawn) {
        const auto count = map.pixels.size();
        return scheduling::every(scheduling::within("count", count, 1U, std::max(count, 1UZ)), scheduling::finite("frame", clearance.frame), scheduling::finite("gap", clearance.gap))
            .and_then([&] { return scheduling::within("width", map.width, 1U, count); })
            .and_then([&] { return scheduling::within("count", count, 1U, count - count % map.width); })
            .transform([&] {
                Path_record made{};
                const auto measured = [&](const vector_contour& row) {
                    Measured_contour line{drawn, row};
                    return line.curves.empty() ? std::nullopt : std::optional{std::move(line)};
                };
                std::ranges::for_each(drawn.contours | std::views::transform(measured) | std::views::join, [&](const Measured_contour& line) { map.cut(made, line); });
                return made;
            });
    };
    return scheduling::stated([&] { return Outlined_paths::trace(*paths).and_then(cleared); }, storage, size, refusal);
}

extern "C" auto vector_paths_blend(const vector_paths* from, const vector_paths* to, vector_path_blend blend, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    const auto paired = [&](const Outlined_paths& first, const Outlined_paths& last) { return blended(first, last, blend); };
    return scheduling::stated([&] { return data::outcomes::build_from<scheduling_refusal>(paired, Outlined_paths::trace(*from), Outlined_paths::trace(*to)); }, storage, size, refusal);
}

}

#pragma clang assume_nonnull end
