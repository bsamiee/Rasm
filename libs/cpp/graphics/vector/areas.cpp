#include "areas.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "drawings.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/vectors.h"
#include "paths.h"
#include "paths.hpp"

#pragma clang assume_nonnull begin

namespace graphics::vector {

namespace {

using scheduling::within;

// --- [CROSSINGS]

auto winding(const Quadratic& edge, simd_double2 at) -> int {
    const auto rises = edge.end.y > edge.start.y;
    const auto meets = [&] {
        const auto slope = edge.control.y - edge.start.y;
        const auto bend = edge.start.y - 2 * edge.control.y + edge.end.y;
        const auto rest = edge.start.y - at.y;
        const auto root = slope + std::copysign(std::sqrt(std::max(slope * slope - bend * rest, 0.0)), rises ? 1.0 : -1.0);
        return edge.at(root != 0 ? std::clamp(-rest / root, 0.0, 1.0) : 0.0).x < at.x;
    };
    const bool spans = edge.low().y <= at.y && at.y < edge.high().y;
    return spans && (edge.high().x < at.x || (edge.low().x < at.x && meets())) ? (rises ? -1 : 1) : 0;
}

// --- [TYPES] ---------------------------------------------------------------------------

class Edges {
public:
    explicit Edges(std::vector<Quadratic> edges)
        : sorted_{std::move(edges)}, highest_(sorted_.size()) {
        std::ranges::sort(sorted_, {}, [](const Quadratic& edge) static { return edge.low().y; });
        static_cast<void>(reach(0U, sorted_.size()));
    }

    auto all() const -> std::span<const Quadratic> { return sorted_; }

    template <typename State>
    auto over(double low, double high, State held, const auto& step) const -> State {
        return over(0U, sorted_.size(), low, high, std::move(held), step);
    }

private:
    auto reach(std::size_t first, std::size_t last) -> double {
        const auto middle = std::midpoint(first, last);
        const auto own = [&] { return highest_[middle] = std::max({sorted_[middle].high().y, reach(first, middle), reach(middle + 1U, last)}); };
        return first < last ? own() : -std::numeric_limits<double>::infinity();
    }

    template <typename State>
    auto over(std::size_t first, std::size_t last, double low, double high, State held, const auto& step) const -> State {
        const auto middle = std::midpoint(first, last);
        const auto own = [&] {
            auto before = over(first, middle, low, high, std::move(held), step);
            const auto after = [&] { return over(middle + 1U, last, low, high, std::invoke(step, std::move(before), sorted_[middle]), step); };
            return sorted_[middle].low().y <= high ? after() : before;
        };
        return first < last && low <= highest_[middle] ? own() : held;
    }

    std::vector<Quadratic> sorted_;
    std::vector<double> highest_;
};

struct Exposure {
    const Edges& edges;
    vector_fill_rule rule;
    double clearance;

    auto inside(simd_double2 at) const -> bool {
        const auto winding = edges.over(at.y, at.y, 0, [&](int sum, const Quadratic& edge) { return sum + winding(edge, at); });
        return rule == vector_fill_rule_evenodd ? winding % 2 != 0 : winding != 0;
    }

    auto side(const Quadratic& edge, double t) const -> int {
        const auto along = edge.velocity(t);
        const auto heading = unit(simd_length_squared(along) > 0 ? along : edge.end - edge.start);
        const auto left = clearance * simd_double2{-heading.y, heading.x};
        return int{inside(edge.at(t) + left)} - int{inside(edge.at(t) - left)};
    }

    auto crowded(const Quadratic& edge) const -> bool {
        return edges.over(edge.low().y, edge.high().y, false, [&](bool held, const Quadratic& other) {
            const auto low = simd_max(edge.low(), other.low());
            const auto high = simd_min(edge.high(), other.high());
            const auto ends = [&](const Quadratic& own) { return met(low, own.start) || met(low, own.end); };
            const bool joint = met(low, high) && ends(edge) && ends(other);
            return held || (&other != &edge && low.x <= high.x && low.y <= high.y && !joint);
        });
    }

    auto exposed(const Quadratic& edge) const -> std::vector<Quadratic> {
        struct Run {
            double from;
            int side;
        };

        constexpr auto halvings = 40;
        const auto probes = crowded(edge) ? 32 : 1;
        const auto place = [&](int probe) { return (probe + 0.5) / probes; };
        std::vector<Quadratic> kept{};
        const auto close = [&](const Run& run, double to) {
            const auto held = edge.part(run.from, to);
            kept.append_range(std::views::repeat(run.side > 0 ? held : held.reversed(), run.side != 0 ? 1 : 0));
        };
        const auto last = std::ranges::fold_left(std::views::iota(1, probes), Run{.from = 0, .side = side(edge, place(0))}, [&](const Run& open, int probe) {
            const auto next = side(edge, place(probe));
            const auto turned = [&] {
                const auto [low, high] = std::ranges::fold_left(std::views::repeat(0, halvings), std::pair{place(probe - 1), place(probe)}, [&](const std::pair<double, double>& between, int) {
                    const auto middle = std::midpoint(between.first, between.second);
                    return side(edge, middle) == open.side ? std::pair{middle, between.second} : std::pair{between.first, middle};
                });
                const auto at = std::midpoint(low, high);
                close(open, at);
                return Run{.from = at, .side = next};
            };
            return next == open.side ? open : turned();
        });
        close(last, 1);
        return kept;
    }
};

struct Area_record {
    std::vector<field_tree_leaf> leaves{};
    float seam{};

    auto write(std::span<std::byte> room) const -> std::size_t {
        const auto count = static_cast<std::uint32_t>(leaves.size());
        const auto needed = field_outline_tree_size(count);
        std::ranges::for_each(std::views::repeat(room.data(), needed <= room.size() ? 1 : 0),
            [&](std::byte* into) { field_outline_tree_write(leaves.data(), count, seam, static_cast<field_tree*>(__builtin_assume_aligned(into, alignof(field_tree)))); });
        return needed;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto spread_of(std::span<const Quadratic> edges) -> vector_area {
    const auto origin = edges.empty() ? simd_double2{0, 0} : edges.front().start;
    const auto moments = std::ranges::fold_left(edges, std::pair<simd_double3, simd_double3>{}, [&](const auto& sum, const Quadratic& edge) {
        const auto place = [&](double t) { return edge.at(t) - origin; };
        const auto first = integrated(0, 1, [&](double t) {
            const auto at = place(t);
            const auto rate = edge.velocity(t);
            return simd_double3{0.5 * (at.x * rate.y - at.y * rate.x), 0.5 * at.x * at.x * rate.y, -0.5 * at.y * at.y * rate.x};
        });
        const auto second = integrated(0, 1, [&](double t) {
            const auto at = place(t);
            const auto rate = edge.velocity(t);
            return simd_double3{at.x * at.x * at.x * rate.y / 3, -at.y * at.y * at.y * rate.x / 3, 0.5 * at.x * at.x * at.y * rate.y};
        });
        return std::pair{sum.first + first, sum.second + second};
    });
    const auto& [first, second] = moments;
    const auto described = [&] {
        const auto middle = simd_double2{first.y, first.z} / first.x;
        const auto across = second.x / first.x - middle.x * middle.x;
        const auto down = second.y / first.x - middle.y * middle.y;
        const auto skew = second.z / first.x - middle.x * middle.y;
        const auto mean = 0.5 * (across + down);
        const auto reach = std::hypot(0.5 * (across - down), skew);
        const auto angle = reach > 0x1p-20 * mean ? 0.5 * std::atan2(skew, 0.5 * (across - down)) : 0.0;
        const auto side = [](double variance) static { return std::sqrt(12 * std::max(variance, 0.0)); };
        return vector_area{
            .middle = packed(origin + middle), .along = packed({std::cos(angle), std::sin(angle)}), .size = packed({side(mean + reach), side(mean - reach)}), .covered = static_cast<float>(first.x)
        };
    };
    return first.x > 0 ? described() : vector_area{.middle = packed(origin), .along = {1, 0}, .size = {0, 0}, .covered = 0};
}

auto enclosed(const vector_paths& paths, vector_fill_rule rule, float flatness, std::span<vector_area> areas) -> std::expected<Area_record, scheduling_refusal> {
    constexpr auto rounding = 0x1p-20;
    constexpr auto widest = double{std::numeric_limits<float>::max()};
    const auto needs = vector_paths_outline(paths, nullptr, nullptr, nullptr);
    const auto traced = [&]() -> std::expected<Area_record, scheduling_refusal> {
        std::vector<vector_curve> curves(needs.curve_count);
        std::vector<vector_contour> contours(needs.contour_count);
        std::vector<std::uint32_t> before(paths.path_count + 1U);
        vector_paths_outline(paths, curves.data(), contours.data(), before.data());
        const auto farthest = std::ranges::fold_left(curves, 0.0, [](double most, const vector_curve& curve) static {
            return std::ranges::fold_left(Cubic::of(curve).controls, most, [](double held, simd_double2 at) static { return std::max(held, simd_reduce_max(simd_abs(at))); });
        });
        const auto seam = rounding * farthest;
        const auto finest = std::max(double{flatness}, 0.25 * seam);
        Area_record record{.seam = static_cast<float>(seam)};
        std::ranges::for_each(std::views::indices(paths.path_count), [&](std::size_t path) {
            std::vector<Quadratic> pieces{};
            std::ranges::for_each(std::span{contours}.subspan(before[path], before[path + 1U] - before[path]),
                [&](const vector_contour& contour) { pieces.append_range(closed_pieces(std::span{curves}.subspan(contour.first_curve, contour.curve_count), finest)); });
            const Edges edges{std::move(pieces)};
            const Exposure exposure{.edges = edges, .rule = rule, .clearance = 0x1p-36 * farthest};
            const auto kept = edges.all() | std::views::transform([&](const Quadratic& edge) { return exposure.exposed(edge); }) | std::views::join | std::ranges::to<std::vector>();
            record.leaves.append_range(kept | std::views::transform([&](const Quadratic& edge) {
                const auto source = static_cast<std::uint32_t>(path);
                return std::array{edge.part(0, 0.5).leaf(source), edge.part(0.5, 1).leaf(source)};
            }) | std::views::join);
            std::ranges::for_each(areas.subspan(std::min(path, areas.size())) | std::views::take(1), [&](vector_area& area) { area = spread_of(kept); });
        });
        return within("paths.points", record.leaves.size(), 0.0, field_tree_leaf_limit).transform([&] { return std::move(record); });
    };
    return within("paths.verbs", needs.curve_count, paths.verb_count > 0U ? 1.0 : 0.0, vector_curve_limit).and_then([&] { return within("flatness", flatness, 0.0, widest); }).and_then(traced);
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto vector_paths_areas(
    const vector_paths* paths, vector_fill_rule rule, float flatness, vector_area* _Nullable areas, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated(
        [&] { return graphics::vector::enclosed(*paths, rule, flatness, std::views::counted(areas, areas != nullptr ? static_cast<std::ptrdiff_t>(paths->path_count) : 0)); }, storage, size, refusal);
}

#pragma clang assume_nonnull end
