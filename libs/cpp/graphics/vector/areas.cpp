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

auto same(simd_double2 one, simd_double2 other) -> bool { return one.x == other.x && one.y == other.y; }

// --- [TYPES] ---------------------------------------------------------------------------

struct Edge {
    simd_double2 start;
    simd_double2 control;
    simd_double2 end;

    auto at(double t) const -> simd_double2 {
        const auto s = 1 - t;
        return s * s * start + 2 * s * t * control + t * t * end;
    }

    auto velocity(double t) const -> simd_double2 { return 2 * ((1 - t) * (control - start) + t * (end - control)); }

    auto part(double from, double to) const -> Edge {
        const auto first = start + from * (control - start);
        const auto last = control + from * (end - control);
        return {.start = at(from), .control = first + to * (last - first), .end = at(to)};
    }

    auto reversed() const -> Edge { return {.start = end, .control = control, .end = start}; }

    auto low() const -> simd_double2 { return simd_min(start, end); }

    auto high() const -> simd_double2 { return simd_max(start, end); }

    auto monotone() const -> std::vector<Edge> {
        const auto slope = start - control;
        const auto bend = slope - (control - end);
        const auto turn = [](double rise, double curve) static {
            const auto t = rise / curve;
            return t > 0 && t < 1 ? t : 0.0;
        };
        std::array cuts{0.0, turn(slope.x, bend.x), turn(slope.y, bend.y), 1.0};
        std::ranges::sort(cuts);
        return cuts | std::views::adjacent_transform<2>([this](double from, double to) {
            auto made = part(from, to);
            made.control = simd_clamp(made.control, made.low(), made.high());
            return made;
        }) | std::views::filter([](const Edge& edge) static {
            return !same(edge.start, edge.end);
        }) | std::ranges::to<std::vector>();
    }

    auto winding(simd_double2 at) const -> int {
        const auto rises = end.y > start.y;
        const auto meets = [&] {
            const auto slope = control.y - start.y;
            const auto bend = start.y - 2 * control.y + end.y;
            const auto rest = start.y - at.y;
            const auto root = slope + std::copysign(std::sqrt(std::max(slope * slope - bend * rest, 0.0)), rises ? 1.0 : -1.0);
            return this->at(root != 0 ? std::clamp(-rest / root, 0.0, 1.0) : 0.0).x < at.x;
        };
        const bool spans = low().y <= at.y && at.y < high().y;
        return spans && (high().x < at.x || (low().x < at.x && meets())) ? (rises ? -1 : 1) : 0;
    }
};

class Edges {
public:
    explicit Edges(std::vector<Edge> edges)
        : sorted_{std::move(edges)}, highest_(sorted_.size()) {
        std::ranges::sort(sorted_, {}, [](const Edge& edge) static { return edge.low().y; });
        static_cast<void>(reach(0U, sorted_.size()));
    }

    auto all() const -> std::span<const Edge> { return sorted_; }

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

    std::vector<Edge> sorted_;
    std::vector<double> highest_;
};

struct Exposure {
    const Edges& edges;
    vector_fill_rule rule;
    double clearance;

    auto inside(simd_double2 at) const -> bool {
        const auto winding = edges.over(at.y, at.y, 0, [&](int sum, const Edge& edge) { return sum + edge.winding(at); });
        return rule == vector_fill_rule_evenodd ? winding % 2 != 0 : winding != 0;
    }

    auto side(const Edge& edge, double t) const -> int {
        const auto along = edge.velocity(t);
        const auto heading = unit(simd_length_squared(along) > 0 ? along : edge.end - edge.start);
        const auto left = clearance * simd_double2{-heading.y, heading.x};
        return int{inside(edge.at(t) + left)} - int{inside(edge.at(t) - left)};
    }

    auto crowded(const Edge& edge) const -> bool {
        return edges.over(edge.low().y, edge.high().y, false, [&](bool held, const Edge& other) {
            const auto low = simd_max(edge.low(), other.low());
            const auto high = simd_min(edge.high(), other.high());
            const auto ends = [&](const Edge& own) { return same(low, own.start) || same(low, own.end); };
            const bool joint = same(low, high) && ends(edge) && ends(other);
            return held || (&other != &edge && low.x <= high.x && low.y <= high.y && !joint);
        });
    }

    auto exposed(const Edge& edge) const -> std::vector<Edge> {
        struct Run {
            double from;
            int side;
        };

        constexpr auto halvings = 40;
        const auto probes = crowded(edge) ? 32 : 1;
        const auto place = [&](int probe) { return (probe + 0.5) / probes; };
        std::vector<Edge> kept{};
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

auto flattened(const Cubic& curve, double from, double to, double flatness) -> std::vector<Edge> {
    constexpr std::array farthest{0.2113248654051871, 0.7886751345948129};
    const auto middle = std::midpoint(from, to);
    const auto start = curve.at(from);
    const auto end = curve.at(to);
    const Edge whole{.start = start, .control = 2 * curve.at(middle) - 0.5 * (start + end), .end = end};
    const bool near = std::ranges::all_of(farthest, [&](double t) { return simd_distance(curve.at(std::lerp(from, to, t)), whole.at(t)) <= flatness; });
    const auto halves = [&] {
        auto made = flattened(curve, from, middle, flatness);
        made.append_range(flattened(curve, middle, to, flatness));
        return made;
    };
    return near || to - from <= 0x1p-12 ? std::vector{whole} : halves();
}

auto spread_of(std::span<const Edge> edges) -> vector_area {
    const auto origin = edges.empty() ? simd_double2{0, 0} : edges.front().start;
    const auto moments = std::ranges::fold_left(edges, std::pair<simd_double3, simd_double3>{}, [&](const auto& sum, const Edge& edge) {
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

auto halves_of(const Edge& edge, std::uint32_t source) -> std::array<field_tree_leaf, 2> {
    const auto leaf = [&](const Edge& half) {
        const auto place = [](simd_double2 at) static { return packed_float3{static_cast<float>(at.x), static_cast<float>(at.y), 0.0F}; };
        return field_tree_leaf{
            .start = place(half.start),
            .start_along = 0.0F,
            .control = place(half.control),
            .end_along = 0.0F,
            .end = place(half.end),
            .source = source,
            .widths = {0.0F, 0.0F},
            .shares = {0.0F, 1.0F},
            .contour = field_none
        };
    };
    return {leaf(edge.part(0, 0.5)), leaf(edge.part(0.5, 1))};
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
        const auto outline_of = [&](const vector_contour& contour) {
            const auto own = std::span{curves}.subspan(contour.first_curve, contour.curve_count);
            auto closed = own | std::ranges::to<std::vector>();
            closed.push_back(vector_line(own.back().end, own.front().start));
            return closed
                   | std::views::transform([&](const vector_curve& curve) { return flattened(Cubic::of(curve), 0, 1, finest); })
                   | std::views::join
                   | std::views::transform([](const Edge& edge) static { return edge.monotone(); })
                   | std::views::join
                   | std::ranges::to<std::vector>();
        };
        Area_record record{.seam = static_cast<float>(seam)};
        std::ranges::for_each(std::views::indices(paths.path_count), [&](std::size_t path) {
            std::vector<Edge> pieces{};
            std::ranges::for_each(std::span{contours}.subspan(before[path], before[path + 1U] - before[path]), [&](const vector_contour& contour) { pieces.append_range(outline_of(contour)); });
            const Edges edges{std::move(pieces)};
            const Exposure exposure{.edges = edges, .rule = rule, .clearance = 0x1p-36 * farthest};
            const auto kept = edges.all() | std::views::transform([&](const Edge& edge) { return exposure.exposed(edge); }) | std::views::join | std::ranges::to<std::vector>();
            record.leaves.append_range(kept | std::views::transform([&](const Edge& edge) { return halves_of(edge, static_cast<std::uint32_t>(path)); }) | std::views::join);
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
