#include "hatching.h"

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

#include "data/outcomes/traversal.hpp"
#include "drawings.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/hatch.h"
#include "graphics/shading/vectors.h"
#include "paths.h"
#include "paths.hpp"

#pragma clang assume_nonnull begin

namespace graphics::vector {

namespace {

using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Lane : std::uint8_t { row, turn, drift, start, end, bow, along, across, length, path };

struct Interval {
    double low;
    double high;

    auto length() const -> double { return high - low; }

    auto joined(double at) const -> Interval { return {.low = std::min(low, at), .high = std::max(high, at)}; }

    auto cut(const Interval& other) const -> Interval { return {.low = std::max(low, other.low), .high = std::min(high, other.high)}; }
};

struct Crossing {
    double along;
    int winding;
};

struct Ruled_line {
    simd_double2 origin;
    simd_double2 heading;

    auto across(packed_float2 point) const -> double {
        const auto away = simd_double(simd_float2(point)) - origin;
        return heading.x * away.y - heading.y * away.x;
    }

    auto along(simd_double2 point) const -> double { return simd_dot(heading, point - origin); }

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

struct Loose_stroke {
    Interval piece;
    double beside;
    std::uint32_t seed;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CROSSINGS]

auto halved(const std::array<double, 4>& held) -> std::array<std::array<double, 4>, 2> {
    const auto [start, leaving, arriving, end] = held;
    const auto between = std::midpoint(leaving, arriving);
    const std::array first{std::midpoint(start, leaving), std::midpoint(between, std::midpoint(start, leaving))};
    const std::array second{std::midpoint(between, std::midpoint(arriving, end)), std::midpoint(arriving, end)};
    const auto middle = std::midpoint(first[1], second[0]);
    return {{{start, first[0], first[1], middle}, {middle, second[0], second[1], end}}};
}

auto roots(const std::array<double, 4>& heights, Interval share) -> std::vector<double> {
    const auto above = heights | std::views::transform([](double height) static { return height >= 0; });
    const auto turns = std::ranges::count(above | std::views::adjacent_transform<2>(std::not_equal_to{}), true);
    const auto middle = std::midpoint(share.low, share.high);
    const auto split = [&] {
        const auto [first, second] = halved(heights);
        auto found = roots(first, {.low = share.low, .high = middle});
        found.append_range(roots(second, {.low = middle, .high = share.high}));
        return found;
    };
    const bool passes = (heights.front() >= 0) != (heights.back() >= 0);
    return turns == 0 ? std::vector<double>{} : share.length() > 0x1p-40 ? split() : passes ? std::vector{middle} : std::vector<double>{};
}

auto crossings(const vector_curve& curve, const Ruled_line& line) -> std::vector<Crossing> {
    const auto weight = double{curve.weight};
    const std::array heights{line.across(curve.start), weight * line.across(curve.start_control), weight * line.across(curve.end_control), line.across(curve.end)};
    const auto cubic = Cubic::of(curve);
    const auto first = heights.front() >= 0 ? -1 : 1;
    return std::views::enumerate(roots(heights, {.low = 0, .high = 1})) | std::views::transform([&](const auto& root) {
        const auto& [index, t] = root;
        return Crossing{.along = line.along(cubic.at(t)), .winding = index % 2 == 0 ? first : -first};
    }) | std::ranges::to<std::vector>();
}

auto inside(std::span<const vector_curve> outline, const Ruled_line& line, vector_fill_rule rule) -> std::vector<Interval> {
    auto met = outline | std::views::transform([&](const vector_curve& curve) { return crossings(curve, line); }) | std::views::join | std::ranges::to<std::vector>();
    std::ranges::sort(met, {}, &Crossing::along);
    const auto held = [&](int winding) { return rule == vector_fill_rule_evenodd ? winding % 2 != 0 : winding != 0; };
    std::vector<double> edges{};
    std::ranges::for_each(met, [&, winding = 0](const Crossing& crossing) mutable {
        const auto before = std::exchange(winding, winding + crossing.winding);
        edges.append_range(std::views::repeat(crossing.along, held(before) != held(winding) ? 1 : 0));
    });
    return std::views::indices(edges.size() / 2U)
           | std::views::transform([&](std::size_t pair) { return Interval{.low = edges[2U * pair], .high = edges[2U * pair + 1U]}; })
           | std::ranges::to<std::vector>();
}

// --- [LINES]

struct Hatcher {
    vector_hatch hatch;
    std::span<const vector_curve> outline;
    vector_fill_rule rule;
    simd_double2 heading{std::cos(double{hatch.family.angle}), std::sin(double{hatch.family.angle})};
    Ruled_line base{.origin = simd_double(simd_float2(hatch.family.origin)), .heading = heading};
    Draws draws{.seed = hatch.seed};
    double spacing{static_cast<double>(hatch.family.spacing)};

    auto spread(auto measure) const -> Interval {
        constexpr auto far = std::numeric_limits<double>::infinity();
        return std::ranges::fold_left(outline, Interval{.low = far, .high = -far}, [&](const Interval& held, const vector_curve& curve) {
            return held.joined(measure(curve.start)).joined(measure(curve.start_control)).joined(measure(curve.end_control)).joined(measure(curve.end));
        });
    }

    auto across() const -> Interval {
        return spread([this](packed_float2 point) { return base.across(point); });
    }

    auto along() const -> Interval {
        return spread([this](packed_float2 point) { return base.along(simd_double(simd_float2(point))); });
    }

    auto lengths() const -> std::span<const float> { return std::span{hatch.family.lengths}.first(hatch.family.dashes); }

    auto period() const -> double {
        return std::ranges::fold_left(lengths(), 0.0, [](double sum, float length) static { return sum + std::abs(double{length}); });
    }

    auto pitch() const -> double {
        constexpr auto overlap = 0.85;
        return std::max(overlap * double{hatch.family.marks.length}, 1.0) * spacing;
    }

    auto most() const -> double {
        const auto run = along().length();
        const auto each = hatch.family.dashes > 0U ? (run / period() + 2) * hatch.family.dashes : hatch.family.marks.length > 0.0F ? run / pitch() + 2 : 1.0;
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

    static auto draw(Path_record& made, const Bent_line& line, const Interval& piece) -> void {
        const std::array straight{packed(line.at(piece.low)), packed(line.at(piece.high))};
        const std::array bent{straight[0], packed(line.control(piece.low, piece.high)), straight[1]};
        const bool bends = std::abs(line.height) > 0 && piece.length() > 0;
        made.verbs.append_range(std::array{vector_verb_move, bends ? vector_verb_quadratic : vector_verb_line});
        made.points.append_range(bends ? std::span<const packed_float2>{bent} : std::span<const packed_float2>{straight});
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

    auto cover(Path_record& made) const -> void {
        const auto range = across();
        const auto middle = std::midpoint(along().low, along().high);
        const auto strays = 0.5 * double{hatch.family.marks.unevenness};
        const auto first = std::ceil(range.low / spacing - strays);
        const auto count = static_cast<std::int64_t>(std::floor(range.high / spacing + strays) - first) + 1;
        std::ranges::for_each(std::views::indices(std::max(count, std::int64_t{0})), [&](std::int64_t index) {
            const auto number = first + static_cast<double>(index);
            rule_row(made, line_at(number, middle), number);
        });
    }

    static auto row_of(double number) -> std::uint32_t { return static_cast<std::uint32_t>(static_cast<std::int64_t>(number)); }
};

// --- [REFUSALS]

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
        Limit{"hatches.bow", hatch.bow, 0, 0.5}
    };
    return limited(limits, row);
}

auto hatched(std::span<const vector_hatch> hatches, const vector_paths& area, vector_fill_rule rule) -> std::expected<Path_record, scheduling_refusal> {
    auto [curves, contours, before] = outlined(area);
    curves.append_range(contours | std::views::transform([&](const vector_contour& contour) {
        return vector_line(curves[contour.first_curve + contour.curve_count - 1U].end, curves[contour.first_curve].start);
    }) | std::ranges::to<std::vector>());
    return data::outcomes::fold(std::views::enumerate(hatches), Path_record{}, [&](Path_record made, const auto& entry) {
        const auto& [index, hatch] = entry;
        const auto row = static_cast<std::uint32_t>(index + 1);
        return ruled(hatch, row).and_then([&] {
            const Hatcher hatcher{.hatch = hatch, .outline = curves, .rule = rule};
            const auto least = double{hatch.family.spacing} * (hatcher.most() + static_cast<double>(made.verbs.size())) / static_cast<double>(vector_curve_limit);
            return within("hatches.family.spacing", hatch.family.spacing, least, std::numeric_limits<float>::max(), row).transform([&] {
                std::ranges::for_each(std::views::repeat(hatcher, curves.empty() ? 0 : 1), [&](const Hatcher& held) { held.cover(made); });
                return std::move(made);
            });
        });
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto vector_paths_hatch(const vector_hatch* _Nullable hatches,
    std::size_t count,
    const vector_paths* area,
    vector_fill_rule rule,
    void* _Nullable storage,
    std::size_t size,
    scheduling_refusal* _Nullable refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::vector::hatched(graphics::scheduling::listed(hatches, count), *area, rule); }, storage, size, refusal);
}

#pragma clang assume_nonnull end
