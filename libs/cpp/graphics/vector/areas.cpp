#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/fields/strokes.h"
#include "graphics/shading/vectors.h"
#include "nearest.h"
#include "paths.h"
#include "paths.hpp"

#pragma clang assume_nonnull begin

namespace graphics::vector {

namespace {

using scheduling::every;
using scheduling::greatest_finite;
using scheduling::within;

// --- [CROSSINGS]

struct Crossing {
    double along;
    int winding;
};

auto crossing(const Quadratic& edge, double height) -> Crossing {
    const bool rises = edge.end.y > edge.start.y;
    const auto slope = edge.control.y - edge.start.y;
    const auto bend = edge.start.y - 2 * edge.control.y + edge.end.y;
    const auto rest = edge.start.y - height;
    const auto root = slope + std::copysign(std::sqrt(std::max(slope * slope - bend * rest, 0.0)), rises ? 1.0 : -1.0);
    const bool spans = edge.low().y <= height && height < edge.high().y;
    return {.along = edge.at(std::abs(root) > 0 ? std::clamp(-rest / root, 0.0, 1.0) : 0.0).x, .winding = spans ? (rises ? -1 : 1) : 0};
}

auto filled(int winding, vector_fill_rule rule) -> bool { return rule == vector_fill_rule_evenodd ? winding % 2 != 0 : winding != 0; }

auto finest_of(std::span<const vector_curve> curves) -> double {
    constexpr auto rounding = 0x1p-22;
    return rounding * std::ranges::fold_left(curves, 0.0, [](double most, const vector_curve& curve) static {
        return std::ranges::fold_left(Cubic::of(curve).controls, most, [](double held, simd_double2 at) static { return std::max(held, simd_reduce_max(simd_abs(at))); });
    });
}

// --- [AREAS] ---------------------------------------------------------------------------

class Edges {
public:
    explicit Edges(std::vector<Quadratic> edges)
        : sorted_{std::move(edges)}, highest_(sorted_.size()) {
        std::ranges::sort(sorted_, {}, [](const Quadratic& edge) static { return edge.low().y; });
        static_cast<void>(reach(0U, sorted_.size()));
    }

    auto all() const [[clang::lifetimebound]] -> std::span<const Quadratic> { return sorted_; }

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
        return filled(edges.over(at.y,
                          at.y,
                          0,
                          [&](int sum, const Quadratic& edge) {
                              const auto met = crossing(edge, at.y);
                              return sum + (met.along < at.x ? met.winding : 0);
                          }),
            rule);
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
            .middle = packed(origin + middle),
            .along = packed(simd_double2{std::cos(angle), std::sin(angle)}),
            .size = packed(simd_double2{side(mean + reach), side(mean - reach)}),
            .covered = static_cast<float>(first.x)
        };
    };
    return first.x > 0 ? described() : vector_area{.middle = packed(origin), .along = {1, 0}, .size = {0, 0}, .covered = 0};
}

auto enclosed(const vector_paths& paths, vector_fill_rule rule, float flatness, std::span<vector_area> areas) -> std::expected<Area_record, scheduling_refusal> {
    const auto needs = vector_paths_outline(paths, nullptr, nullptr, nullptr);
    const auto traced = [&]() -> std::expected<Area_record, scheduling_refusal> {
        const auto [curves, contours, before] = outlined(paths);
        const auto seam = 4 * finest_of(curves);
        const auto finest = std::max(double{flatness}, finest_of(curves));
        Area_record record{.seam = static_cast<float>(seam)};
        std::ranges::for_each(std::views::indices(paths.path_count), [&](std::size_t path) {
            std::vector<Quadratic> pieces{};
            std::ranges::for_each(std::span{contours}.subspan(before[path], before[path + 1U] - before[path]),
                [&](const vector_contour& contour) { pieces.append_range(closed_pieces(std::span{curves}.subspan(contour.first_curve, contour.curve_count), finest)); });
            const Edges edges{std::move(pieces)};
            const Exposure exposure{.edges = edges, .rule = rule, .clearance = 0x1p-16 * seam};
            const auto kept = edges.all() | std::views::transform([&](const Quadratic& edge) { return exposure.exposed(edge); }) | std::views::join | std::ranges::to<std::vector>();
            record.leaves.append_range(kept | std::views::transform([&](const Quadratic& edge) {
                const auto source = static_cast<std::uint32_t>(path);
                return std::array{edge.part(0, 0.5).leaf(source), edge.part(0.5, 1).leaf(source)};
            }) | std::views::join);
            std::ranges::for_each(areas.subspan(std::min(path, areas.size())) | std::views::take(1), [&](vector_area& area) { area = spread_of(kept); });
        });
        return within("paths.points", record.leaves.size(), 0.0, field_tree_leaf_limit).transform([&] { return std::move(record); });
    };
    return every(within("paths.verbs", needs.curve_count, paths.verb_count > 0U ? 1.0 : 0.0, vector_curve_limit), within("flatness", flatness, 0.0, greatest_finite)).and_then(traced);
}

// --- [ARCS] ----------------------------------------------------------------------------

auto snapped(const Quadratic& piece) -> Quadratic {
    constexpr auto steps = double{vector_pixel_steps};
    const auto place = [](simd_double2 at) static { return simd_double2{std::rint(at.x * steps) / steps, std::rint(at.y * steps) / steps}; };
    Quadratic made{.start = place(piece.start), .control = piece.control, .end = place(piece.end)};
    made.control = simd_clamp(made.control, made.low(), made.high());
    return made;
}

auto leaves_over(const Quadratic& piece) -> std::uint32_t {
    constexpr auto side = 4.0;
    return 2U * std::max(static_cast<std::uint32_t>(std::ceil(simd_reduce_max(piece.high() - piece.low()) / side)), 1U);
}

auto each_piece(std::span<const vector_arc> arcs, const auto& emit) -> void {
    std::ranges::for_each(arcs, [&](const vector_arc& arc) {
        const Quadratic whole{.start = wide(arc.start), .control = wide(arc.control), .end = wide(arc.end)};
        std::ranges::for_each(whole.monotone() | std::views::filter(&Quadratic::extended), [&](const Quadratic& piece) { emit(snapped(piece), arc.placed); });
    });
}

auto leaf_count(std::span<const vector_arc> arcs) -> std::uint32_t {
    std::uint32_t count{};
    each_piece(arcs, [&](const Quadratic& piece, std::uint32_t) { count = std::min(count + leaves_over(piece), 2U * field_tree_leaf_limit); });
    return count;
}

// --- [HATCHES] -------------------------------------------------------------------------

enum class Lane : std::uint8_t { row, turn, drift, start, end, bow, along, across, length, path, joint };

struct Interval {
    double low;
    double high;

    auto length() const -> double { return high - low; }

    auto joined(double at) const -> Interval { return {.low = std::min(low, at), .high = std::max(high, at)}; }

    auto cut(const Interval& other) const -> Interval { return {.low = std::max(low, other.low), .high = std::min(high, other.high)}; }
};

struct Ruled_line {
    simd_double2 origin;
    simd_double2 heading;

    auto place(simd_double2 point) const -> simd_double2 {
        const auto away = point - origin;
        return {simd_dot(heading, away), heading.x * away.y - heading.y * away.x};
    }

    auto place(const Quadratic& edge) const -> Quadratic { return {.start = place(edge.start), .control = place(edge.control), .end = place(edge.end)}; }

    auto at(double along) const -> simd_double2 { return origin + along * heading; }
};

struct Bent_line {
    Ruled_line line;
    Interval drawn;
    double height;

    auto at(double along) const -> simd_double2 {
        const auto share = (along - drawn.low) / drawn.length();
        return line.at(along) + 4 * height * share * (1 - share) * simd_double2{-line.heading.y, line.heading.x};
    }

    auto control(double from, double to) const -> simd_double2 {
        const auto share = (from - drawn.low) / drawn.length();
        const auto rise = 4 * height * (1 - 2 * share) / drawn.length();
        return at(from) + 0.5 * (to - from) * (line.heading + rise * simd_double2{-line.heading.y, line.heading.x});
    }
};

struct Dash {
    Interval piece;
    bool dot;
};

struct Strand {
    std::vector<Bent_line> lines;
    std::uint32_t seed;
};

struct Loose_stroke {
    Interval piece;
    double beside;
    std::uint32_t seed;
};

auto inside(std::span<const Quadratic> outline, const Ruled_line& line, vector_fill_rule rule) -> std::vector<Interval> {
    const auto reaches = [](const Quadratic& edge) static { return std::min({edge.start.y, edge.control.y, edge.end.y}) <= 0 && std::max({edge.start.y, edge.control.y, edge.end.y}) >= 0; };
    auto met = outline
               | std::views::transform([&](const Quadratic& edge) { return line.place(edge); })
               | std::views::filter(reaches)
               | std::views::transform(&Quadratic::monotone)
               | std::views::join
               | std::views::transform([](const Quadratic& edge) static { return crossing(edge, 0); })
               | std::views::filter([](const Crossing& found) static { return found.winding != 0; })
               | std::ranges::to<std::vector>();
    std::ranges::sort(met, {}, &Crossing::along);
    std::vector<double> edges{};
    std::ranges::for_each(met, [&, winding = 0](const Crossing& found) mutable {
        const auto before = std::exchange(winding, winding + found.winding);
        edges.append_range(std::views::repeat(found.along, filled(before, rule) != filled(winding, rule) ? 1 : 0));
    });
    return std::views::indices(edges.size() / 2U)
           | std::views::transform([&](std::size_t pair) { return Interval{.low = edges[2U * pair], .high = edges[2U * pair + 1U]}; })
           | std::ranges::to<std::vector>();
}

struct Hatcher {
    vector_hatch hatch;
    std::span<const Quadratic> outline;
    vector_fill_rule rule;
    simd_double2 heading{std::cos(double{hatch.family.angle}), std::sin(double{hatch.family.angle})};
    Ruled_line base{.origin = simd_double(simd_float2(hatch.family.origin)) + simd_double2{hatch.start[0], hatch.start[1]}, .heading = heading};
    Draws draws{.seed = hatch.seed};
    double spacing{static_cast<double>(hatch.family.spacing)};

    auto spread(auto lane) const -> Interval {
        constexpr auto far = std::numeric_limits<double>::infinity();
        return std::ranges::fold_left(outline, Interval{.low = far, .high = -far}, [&](const Interval& held, const Quadratic& edge) {
            const auto placed = base.place(edge);
            return held.joined(lane(placed.start)).joined(lane(placed.control)).joined(lane(placed.end));
        });
    }

    auto across() const -> Interval {
        return spread([](simd_double2 at) static { return at.y; });
    }

    auto along() const -> Interval {
        return spread([](simd_double2 at) static { return at.x; });
    }

    auto lengths() const -> std::span<const float> { return std::span{hatch.family.lengths}.first(hatch.family.dashes); }

    auto period() const -> double {
        return std::ranges::fold_left(lengths(), 0.0, [](double sum, float length) static { return sum + std::abs(double{length}); });
    }

    auto pitch() const -> double { return double{hatch_pitch(hatch.family.marks)} * spacing; }

    auto most() const -> double {
        const auto run = along().length();
        const auto each = hatch.family.dashes > 0U ? (run / period() + 2) * hatch.family.dashes : hatch.family.marks.length > 0.0F ? run / pitch() + 2 : 2.0;
        return outline.empty() ? 0.0 : (across().length() / spacing + 1) * each;
    }

    // --- [PIECES]

    auto dashes(const Interval& drawn, double phase) const -> std::vector<Interval> {
        const auto whole = period();
        const auto count = lengths().size();
        const auto starts = totals(lengths() | std::views::transform([](float length) static { return std::abs(double{length}); }) | std::ranges::to<std::vector>());
        const auto first = std::floor((drawn.low - phase) / whole);
        const auto turns = static_cast<std::size_t>(std::floor((drawn.high - phase) / whole) - first) + 1U;
        return std::views::indices(turns * count)
               | std::views::filter([&](std::size_t place) { return !(lengths()[place % count] < 0.0F); })
               | std::views::transform([&](std::size_t place) {
                     const auto turn = phase + (first + static_cast<double>(place / count)) * whole;
                     return Dash{.piece = drawn.cut({.low = turn + starts[place % count], .high = turn + starts[place % count + 1U]}), .dot = !(lengths()[place % count] > 0.0F)};
                 })
               | std::views::filter([](const Dash& dash) static { return dash.piece.low < dash.piece.high || (dash.dot && dash.piece.low <= dash.piece.high); })
               | std::views::transform(&Dash::piece)
               | std::ranges::to<std::vector>();
    }

    auto strokes(const Interval& drawn, double phase, std::uint32_t row) const -> std::vector<Loose_stroke> {
        const auto& marks = hatch.family.marks;
        const auto half = 0.5 * double{marks.length} * spacing;
        const auto reach = half + 0.5 * double{marks.jitter} * pitch();
        const auto first = std::ceil((drawn.low - phase - reach) / pitch());
        const auto last = std::floor((drawn.high - phase + reach) / pitch());
        return std::views::indices(std::max(static_cast<std::int64_t>(last - first) + 1, std::int64_t{0})) | std::views::transform([&](std::int64_t turn) {
            const auto cell = first + static_cast<double>(turn);
            const auto index = draws.word(row, Lane::path) + static_cast<std::uint32_t>(static_cast<std::int64_t>(cell));
            const auto strayed = [&](Lane lane) { return double{marks.jitter} * (draws.unit(index, lane) - 0.5); };
            const auto center = phase + (cell + strayed(Lane::along)) * pitch();
            const auto length = half * (1 - double{marks.shortening} * draws.unit(index, Lane::length));
            return Loose_stroke{.piece = drawn.cut({.low = center - length, .high = center + length}), .beside = strayed(Lane::across) * spacing, .seed = draws.word(index, Lane::path)};
        }) | std::views::filter([](const Loose_stroke& stroke) static {
            return stroke.piece.low < stroke.piece.high;
        }) | std::ranges::to<std::vector>();
    }

    // --- [PATHS]

    static auto follow(Path_record& made, const Bent_line& line, double from, double to) -> void {
        const std::array bent{packed(line.control(from, to)), packed(line.at(to))};
        const bool bends = std::abs(line.height) > 0 && std::abs(to - from) > 0;
        made.verbs.push_back(bends ? vector_verb_quadratic : vector_verb_line);
        made.points.append_range(std::span{bent}.last(bends ? 2U : 1U));
    }

    static auto draw(Path_record& made, const Bent_line& line, const Interval& piece) -> void {
        made.verbs.push_back(vector_verb_move);
        made.points.append_range(std::array{packed(line.at(piece.low))});
        follow(made, line, piece.low, piece.high);
    }

    auto zigzag(Path_record& made, const Strand& strand) const -> void {
        struct Lift {
            simd_double2 place;
            simd_double2 way;
        };

        add(made, strand.seed, [&] {
            std::ranges::for_each(std::views::enumerate(strand.lines), [&, last = Lift{}](const auto& entry) mutable {
                const auto& [number, line] = entry;
                const auto [low, high] = line.drawn;
                const auto [from, to] = number % 2 == 0 ? std::pair{low, high} : std::pair{high, low};
                const auto start = line.at(from);
                const auto control = line.control(from, to);
                const auto handle = 2.0 / 3 * double{hatch.rounding} * simd_distance(last.place, start);
                const std::array turn{packed(last.place + handle * last.way), packed(start - handle * unit(control - start)), packed(start)};
                const bool rounded = number > 0 && hatch.rounding > 0.0F;
                made.verbs.push_back(number == 0 ? vector_verb_move : rounded ? vector_verb_cubic : vector_verb_line);
                made.points.append_range(std::span{turn}.last(rounded ? 3U : 1U));
                follow(made, line, from, to);
                last = {.place = line.at(to), .way = unit(line.at(to) - control)};
            });
        });
    }

    static auto add(Path_record& made, std::uint32_t seed, std::invocable auto drawing) -> void {
        const auto before = made.verbs.size();
        std::invoke(drawing);
        const auto drawn = static_cast<std::uint32_t>(made.verbs.size() - before);
        made.paths.append_range(std::views::repeat(vector_path{.verb_count = drawn, .sample_count = 0U, .seed = seed, .revision = 0U}, drawn > 0U ? 1 : 0));
    }

    // --- [ROWS]

    auto line_at(double number, double middle) const -> Ruled_line {
        const auto row = row_of(number);
        const auto turned = double{hatch.family.marks.leaning} * (2 * draws.unit(row, Lane::turn) - 1) + double{hatch.drift} * draws.drift(number / 10, Lane::drift);
        const auto place = spacing * (number + double{hatch.family.marks.unevenness} * (draws.unit(row, Lane::row) - 0.5));
        const auto angle = double{hatch.family.angle} + turned;
        const simd_double2 way{std::cos(angle), std::sin(angle)};
        return {.origin = base.origin + place * simd_double2{-heading.y, heading.x} + middle * (heading - way), .heading = way};
    }

    auto lines(const Ruled_line& line, std::uint32_t row) const -> std::vector<Bent_line> {
        return std::views::enumerate(inside(outline, line, rule)) | std::views::transform([&](const auto& entry) {
            const auto& [part, held] = entry;
            const auto index = row + static_cast<std::uint32_t>(part) * 0x9E3779B9U;
            const auto strayed = [&](float share, Lane lane) { return double{share} * held.length() * draws.normal(index, lane); };
            const Interval drawn{
                .low = held.low + double{hatch.clearance.x} + strayed(hatch.scatter.x, Lane::start), .high = held.high - double{hatch.clearance.y} + strayed(hatch.scatter.y, Lane::end)
            };
            const auto side = draws.unit(index, Lane::bow) < double{hatch.same_side} ? 1.0 : -1.0;
            return Bent_line{.line = line, .drawn = drawn, .height = side * double{hatch.bow} * drawn.length()};
        }) | std::views::filter([](const Bent_line& bent) static {
            return bent.drawn.low < bent.drawn.high;
        }) | std::ranges::to<std::vector>();
    }

    auto rule_row(Path_record& made, const Ruled_line& line, double number) const -> void {
        const auto row = row_of(number);
        const auto phase = number * double{hatch.family.shift};
        const auto bent = lines(line, row);
        const bool loose = hatch.family.dashes == 0U && hatch.family.marks.length > 0.0F;
        add(made, draws.word(row, Lane::path), [&] {
            std::ranges::for_each(bent | std::views::take(loose ? 0 : std::ssize(bent)), [&](const Bent_line& own) {
                std::ranges::for_each(hatch.family.dashes > 0U ? dashes(own.drawn, phase) : std::vector{own.drawn}, [&](const Interval& piece) { draw(made, own, piece); });
            });
        });
        std::ranges::for_each(std::views::enumerate(bent) | std::views::take(loose ? std::ssize(bent) : 0), [&](const auto& entry) {
            const auto& [part, own] = entry;
            std::ranges::for_each(strokes(own.drawn, phase, row + static_cast<std::uint32_t>(part)), [&](const Loose_stroke& stroke) {
                auto beside = own;
                beside.line.origin += stroke.beside * simd_double2{-line.heading.y, line.heading.x};
                add(made, stroke.seed, [&] { draw(made, beside, stroke.piece); });
            });
        });
    }

    auto strands(double first, std::int64_t count, double middle) const -> std::vector<Strand> {
        std::vector<Strand> made{};
        std::ranges::for_each(std::views::indices(count), [&, open = std::vector<std::size_t>{}](std::int64_t index) mutable {
            const auto number = first + static_cast<double>(index);
            const auto row = row_of(number);
            const auto own = lines(line_at(number, middle), row);
            const auto before = std::exchange(open, {});
            std::ranges::for_each(std::views::enumerate(own), [&](const auto& entry) {
                const auto& [part, line] = entry;
                const auto place = static_cast<std::size_t>(part);
                const auto seed = row + static_cast<std::uint32_t>(part) * 0x9E3779B9U;
                const bool goes = before.size() == own.size() && draws.unit(seed, Lane::joint) < double{hatch.joined} && made[before[place]].lines.back().drawn.cut(line.drawn).length() > 0;
                made.append_range(std::views::repeat(Strand{.lines = {}, .seed = draws.word(seed, Lane::path)}, goes ? 0 : 1));
                open.push_back(goes ? before[place] : made.size() - 1U);
                made[open.back()].lines.push_back(line);
            });
        });
        return made;
    }

    auto cover(Path_record& made) const -> void {
        const auto range = across();
        const auto middle = std::midpoint(along().low, along().high);
        const auto strays = 0.5 * double{hatch.family.marks.unevenness};
        const auto first = std::ceil(range.low / spacing - strays);
        const auto count = std::max(static_cast<std::int64_t>(std::floor(range.high / spacing + strays) - first) + 1, std::int64_t{0});
        const bool joins = hatch.joined > 0.0F && hatch.family.dashes == 0U && !(hatch.family.marks.length > 0.0F);
        std::ranges::for_each(strands(first, joins ? count : 0, middle), [&](const Strand& strand) { zigzag(made, strand); });
        std::ranges::for_each(std::views::indices(joins ? 0 : count), [&](std::int64_t index) {
            const auto number = first + static_cast<double>(index);
            rule_row(made, line_at(number, middle), number);
        });
    }

    static auto row_of(double number) -> std::uint32_t { return static_cast<std::uint32_t>(static_cast<std::int64_t>(number)); }
};

auto ruled(const vector_hatch& hatch, std::uint32_t row) -> std::expected<void, scheduling_refusal> {
    constexpr auto widest = std::numeric_limits<float>::max();
    constexpr auto least = std::numeric_limits<float>::min();
    const auto& family = hatch.family;
    const auto lengths = std::span{family.lengths}.first(std::min(family.dashes, std::uint32_t{hatch_most_dashes}));
    const auto period = std::ranges::fold_left(lengths, 0.0, [](double sum, float length) static { return sum + std::abs(double{length}); });
    const std::array limits{
        Limit{"hatches.family.spacing", family.spacing, least, widest},
        Limit{"hatches.family.angle", family.angle, -widest, widest},
        Limit{"hatches.family.shift", family.shift, -widest, widest},
        Limit{"hatches.family.dashes", family.dashes, 0, hatch_most_dashes},
        Limit{"hatches.family.lengths", period, family.dashes > 0U ? least : 0.0F, widest},
        Limit{"hatches.family.marks.length", family.marks.length, 0, widest},
        Limit{"hatches.family.marks.unevenness", family.marks.unevenness, 0, 1},
        Limit{"hatches.family.marks.leaning", family.marks.leaning, 0, 0.5},
        Limit{"hatches.drift", hatch.drift, 0, 0.5},
        Limit{"hatches.clearance.x", hatch.clearance.x, 0, widest},
        Limit{"hatches.clearance.y", hatch.clearance.y, 0, widest},
        Limit{"hatches.scatter.x", hatch.scatter.x, 0, 1},
        Limit{"hatches.scatter.y", hatch.scatter.y, 0, 1},
        Limit{"hatches.bow", hatch.bow, 0, 0.5},
        Limit{"hatches.joined", hatch.joined, 0, 1},
        Limit{"hatches.rounding", hatch.rounding, 0, 1}
    };
    return limited(limits, row);
}

auto hatched(std::span<const vector_hatch> hatches, const vector_paths& area, vector_fill_rule rule) -> std::expected<Path_record, scheduling_refusal> {
    const auto drawn = outlined(area);
    const auto outline = drawn.contours | std::views::transform([&, flatness = finest_of(drawn.curves)](const vector_contour& contour) {
        return closed_pieces(std::span{drawn.curves}.subspan(contour.first_curve, contour.curve_count), flatness);
    }) | std::views::join | std::ranges::to<std::vector>();
    return data::outcomes::fold(std::views::enumerate(hatches), Path_record{}, [&](Path_record made, const auto& entry) {
        const auto& [index, hatch] = entry;
        const auto row = static_cast<std::uint32_t>(index + 1);
        return ruled(hatch, row).and_then([&] {
            const Hatcher hatcher{.hatch = hatch, .outline = outline, .rule = rule};
            const auto least = double{hatch.family.spacing} * (hatcher.most() + static_cast<double>(made.verbs.size())) / static_cast<double>(vector_curve_limit);
            return within("hatches.family.spacing", hatch.family.spacing, least, greatest_finite, row).transform([&] {
                std::ranges::for_each(std::views::repeat(hatcher, outline.empty() ? 0 : 1), [&](const Hatcher& held) { held.cover(made); });
                return std::move(made);
            });
        });
    });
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

extern "C" auto vector_paths_hatch(const vector_hatch* _Nullable hatches,
    std::size_t count,
    const vector_paths* area,
    vector_fill_rule rule,
    void* _Nullable storage,
    std::size_t size,
    scheduling_refusal* _Nullable refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::vector::hatched(data::outcomes::borrowed(hatches, count), *area, rule); }, storage, size, refusal);
}

extern "C" size_t vector_outline_tree_size(const vector_arc* _Nullable const arcs, const uint32_t arc_count) noexcept {
    return field_outline_tree_size(graphics::vector::leaf_count(data::outcomes::borrowed(arcs, arc_count)));
}

extern "C" void vector_outline_tree_write(const vector_arc* _Nullable const arcs, const uint32_t arc_count, field_tree* _Nonnull const tree) noexcept {
    constexpr auto seam = 0x1p-7F;
    const auto traced = data::outcomes::borrowed(arcs, arc_count);
    std::vector<field_tree_leaf> leaves;
    leaves.reserve(graphics::vector::leaf_count(traced));
    graphics::vector::each_piece(traced, [&](const graphics::vector::Quadratic& piece, std::uint32_t placed) {
        const auto count = graphics::vector::leaves_over(piece);
        leaves.append_range(std::views::indices(count) | std::views::transform([&, count](std::uint32_t at) {
            const auto share = [count](std::uint32_t step) { return static_cast<double>(step) / count; };
            return piece.part(share(at), share(at + 1U)).leaf(placed);
        }));
    });
    field_outline_tree_write(leaves.data(), static_cast<std::uint32_t>(leaves.size()), seam, tree);
}

extern "C" auto vector_marks_widths(const Stroke_marks marks, vector_width* widths) noexcept -> void {
    constexpr auto rows = std::size_t{vector_marks_width_count} / 2U;
    const auto pressed = [](float pressure, float taper, float from) static {
        const float share = taper > 0.0F ? std::min(from / taper, 1.0F) : 1.0F;
        return std::lerp(pressure, 1.0F, share * share * (3.0F - 2.0F * share));
    };
    std::array<float, 2U * rows> places{};
    std::ranges::transform(std::views::indices(places.size()), places.begin(), [&](std::size_t row) {
        const float share = static_cast<float>(row % rows) / static_cast<float>(rows - 1U);
        return row < rows ? marks.taper.x * share : 1.0F - marks.taper.y * share;
    });
    std::ranges::sort(places);
    std::ranges::transform(places, std::views::counted(widths, std::ssize(places)).begin(), [&](float place) {
        const float width = pressed(marks.pressure.x, marks.taper.x, place) * pressed(marks.pressure.y, marks.taper.y, 1.0F - place);
        return vector_width{.position = place, .left = width, .right = width};
    });
}

#pragma clang assume_nonnull end
