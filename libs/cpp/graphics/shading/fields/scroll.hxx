#pragma once

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "data/parameters/vectors.h"

namespace graphics::shading {

// --- [TYPES] ---------------------------------------------------------------------------

struct Scroll_edge {
    simd_double2 from;
    simd_double2 to;
    double radius{};
    double curl{};
    std::size_t stem{};
    std::uint32_t rank{};
    int sense{};

    auto distance(simd_double2 at) const -> double {
        const auto way = to - from;
        const double square = simd_length_squared(way);
        const double share = square > 0.0 ? std::clamp(simd_dot(at - from, way) / square, 0.0, 1.0) : 0.0;
        return simd_length(at - from - share * way) - radius;
    }

    auto crosses(simd_double2 at) const -> bool { return (from.y > at.y) != (to.y > at.y) && at.x < from.x + (at.y - from.y) * (to.x - from.x) / (to.y - from.y); }
};

struct Scroll_gap {
    simd_double2 center;
    double radius;
};

struct Scroll_joint {
    simd_double2 start;
    simd_double2 heading;
    double length;
    double radius;
    std::size_t stem;
    std::uint32_t rank;
    int sense;

    static auto normal(simd_double2 way) -> simd_double2 { return {-way.y, way.x}; }

    static auto along(const Scroll_edge& edge, Scroll_gap gap, double angle, int turn, double limit) -> std::optional<Scroll_joint> {
        const auto side = edge.to - edge.from;
        const double span = simd_length(side);
        const auto tangent = side / span;
        const auto way = std::cos(angle) * tangent + std::sin(angle) * normal(tangent);
        const auto offset = gap.center - static_cast<double>(turn) * limit * normal(way) - edge.from;
        const double length = simd_dot(offset, normal(tangent)) / std::sin(angle);
        const double past = simd_dot(offset - length * way, tangent);
        return past >= 0.0 && past <= span && length > 0.0
                   ? std::optional{Scroll_joint{.start = edge.from + past * tangent, .heading = way, .length = length, .radius = limit, .stem = edge.stem, .rank = edge.rank + 1U, .sense = turn}}
                   : std::nullopt;
    }
};

class Scroll_room {
public:
    Scroll_room(std::span<const Scroll_edge> boundary, std::span<const Scroll_edge> guide, simd_double2 low, simd_double2 high, double reach, double clearance, double width)
        : boundary_{boundary.begin(), boundary.end()}, guide_{guide.size()}, reach_{reach}, clearance_{clearance}, stems_{guide.begin(), guide.end()} {
        const auto extent = high - low;
        const double spacing = std::max(0.5 * (width + clearance), std::max(extent.x, extent.y) / 128.0);
        const auto across = [spacing](double span) { return static_cast<std::size_t>(std::max(1.0, std::ceil(span / spacing))); };
        columns_ = across(extent.x);
        const auto rows = across(extent.y);
        step_ = extent / simd_make_double2(static_cast<double>(columns_), static_cast<double>(rows));
        gaps_.reserve(columns_ * rows);
        std::ranges::for_each(std::views::indices(columns_ * rows), [&](std::size_t index) {
            const auto cell = simd_make_double2(static_cast<double>(index % columns_), static_cast<double>(index / columns_));
            const auto center = low + (cell + 0.5) * step_;
            gaps_.push_back({.center = center, .radius = available(center)});
        });
    }

    auto stems() const [[clang::lifetimebound]] -> std::span<const Scroll_edge> { return stems_; }

    auto occupy(std::span<const Scroll_edge> added) -> void {
        stems_.append_range(added);
        std::ranges::for_each(gaps_ | std::views::filter([](const Scroll_gap& gap) static { return gap.radius > 0.0; }),
            [&](Scroll_gap& gap) { gap.radius = std::min(gap.radius, nearest(added, gap.center) - clearance_); });
    }

    auto openings(double balance) const -> std::vector<Scroll_gap> {
        const auto peak = [&](std::size_t index) {
            const auto x = index % columns_;
            const auto y = index / columns_;
            const auto axis = [](std::size_t at, std::size_t count) static { return std::views::iota(at > 0UZ ? at - 1UZ : 0UZ, std::min(at + 2UZ, count)); };
            const auto near = std::views::cartesian_product(axis(y, gaps_.size() / columns_), axis(x, columns_)) | std::views::transform([columns = columns_](const auto& cell) {
                const auto& [row, column] = cell;
                return row * columns + column;
            });
            return gaps_[index].radius > 0.0 && std::ranges::none_of(near, [&](std::size_t other) { return gaps_[other].radius > gaps_[index].radius; });
        };
        auto found = std::views::indices(gaps_.size()) | std::views::filter(peak) | std::views::transform([&](std::size_t index) { return gaps_[index]; }) | std::ranges::to<std::vector>();
        std::ranges::stable_sort(found, std::ranges::greater{}, &Scroll_gap::radius);
        const auto separate = std::ranges::fold_left(found, std::vector<Scroll_gap>{}, [](std::vector<Scroll_gap> kept, const Scroll_gap& gap) static {
            const bool overlaps = std::ranges::any_of(kept, [&](const Scroll_gap& other) { return simd_distance(other.center, gap.center) <= other.radius; });
            kept.append_range(std::views::repeat(gap, overlaps ? 0 : 1));
            return kept;
        });
        const bool full = separate.size() > 2UZ && separate.front().radius <= balance * separate[separate.size() / 2UZ].radius;
        return full ? std::vector<Scroll_gap>{} : std::move(found);
    }

    auto refined(Scroll_gap start) const -> Scroll_gap {
        return std::ranges::fold_left(std::views::indices(5), start, [&](Scroll_gap best, int level) {
            const auto stride = std::ldexp(0.5, -level) * step_;
            const auto sample = [&](int index) {
                const auto center = best.center + stride * simd_make_double2(index % 3 - 1, index / 3 - 1);
                return Scroll_gap{.center = center, .radius = available(center)};
            };
            return std::ranges::max(std::views::indices(9) | std::views::transform(sample), {}, &Scroll_gap::radius);
        });
    }

    auto clear(const Scroll_joint& joint, double radius, double angle) const -> bool {
        const double margin = clearance_ + radius;
        const double fork = (2.0 * radius + clearance_) / std::sin(angle);
        const auto steps = static_cast<std::size_t>(std::ceil(std::clamp(joint.length / margin * 2.0, 1.0, 4096.0))) + 1UZ;
        return std::ranges::all_of(std::views::indices(steps), [&](std::size_t step) {
            const double length = joint.length * static_cast<double>(step) / static_cast<double>(steps - 1UZ);
            const auto at = joint.start + length * joint.heading;
            return inside(at) >= margin && std::ranges::none_of(stems_, [&](const Scroll_edge& edge) {
                return edge.distance(at) < margin && !(edge.stem == joint.stem && length <= fork && edge.distance(joint.start) <= fork);
            });
        });
    }

private:
    std::vector<Scroll_edge> boundary_;
    std::size_t guide_;
    double reach_;
    double clearance_;
    std::vector<Scroll_edge> stems_;
    std::vector<Scroll_gap> gaps_{};
    std::size_t columns_{};
    simd_double2 step_{};

    static auto nearest(std::span<const Scroll_edge> edges, simd_double2 at) -> double {
        return std::ranges::fold_left(edges, std::numeric_limits<double>::infinity(), [&](double held, const Scroll_edge& edge) { return std::min(held, edge.distance(at)); });
    }

    auto inside(simd_double2 at) const -> double {
        const auto strip = [&] { return reach_ - nearest(std::span{stems_}.first(guide_), at) - stems_.front().radius; };
        const auto panel = [&] {
            const auto count = std::ranges::count_if(boundary_, [&](const Scroll_edge& edge) { return edge.crosses(at); });
            return (count % 2 != 0 ? 1.0 : -1.0) * nearest(boundary_, at);
        };
        return boundary_.empty() ? strip() : panel();
    }

    auto available(simd_double2 at) const -> double { return std::min(inside(at), nearest(stems_, at)) - clearance_; }
};

}
