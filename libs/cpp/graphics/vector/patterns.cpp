#include <algorithm>
#include <array>
#include <cmath>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <numbers>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "paths.h"
#include "paths.hxx"

#pragma clang assume_nonnull begin

namespace graphics::vector {
namespace {

auto right_of(simd_double2 way) -> simd_double2 { return {-way.y, way.x}; }

auto rotated(simd_double2 way, double radians) -> simd_double2 { return std::cos(radians) * way + std::sin(radians) * right_of(way); }

auto turn_of(simd_double2 from, simd_double2 to) -> double { return std::atan2(simd_dot(right_of(from), to), simd_dot(from, to)); }

struct Reading {
    double size;
    double spacing;
    double scatter;
    double turn;
};

struct Brush {
    vector_pattern row;
    std::span<const vector_pattern_station> stations;

    auto at(double position) const -> Reading {
        const vector_pattern_station plain{.size = 1.0F, .spacing = 1.0F};
        const auto next = std::ranges::upper_bound(stations, position, std::ranges::less{}, [](const vector_pattern_station& value) static { return double{value.position}; });
        const auto& after = stations.empty() ? plain : next == stations.end() ? stations.back() : *next;
        const auto& before = next == stations.begin() ? after : *std::prev(next);
        const auto share = after.position > before.position ? (position - double{before.position}) / (double{after.position} - double{before.position}) : 0;
        const auto mix = [&](float vector_pattern_station::* member) { return std::lerp(double{before.*member}, double{after.*member}, share); };
        return {
            .size = double{row.width} * mix(&vector_pattern_station::size),
            .spacing = double{row.spacing} * mix(&vector_pattern_station::spacing),
            .scatter = double{row.scatter} + mix(&vector_pattern_station::scatter),
            .turn = double{row.turn} + mix(&vector_pattern_station::turn)
        };
    }
};

struct Corner {
    double along;
    simd_double2 entering;
    simd_double2 leaving;
    double angle;
    bool split;
};

struct Interval {
    double first;
    double last;
    double at;
    double extent;
};

struct Run {
    std::reference_wrapper<const Measured_contour> line;
    std::span<const Corner> corners;
    Brush brush;
    double start;
    double end;
    std::uint32_t contour;
    bool wraps;

    auto distance(double along) const -> double { return wraps ? along - std::floor(along / line.get().whole()) * line.get().whole() : std::clamp(along, start, end); }

    auto mark(double along) const -> vector_mark {
        auto result = line.get().at(distance(along), contour);
        const auto corner = std::ranges::lower_bound(corners, along, std::ranges::less{}, &Corner::along);
        const auto bisector = [&] {
            switch (brush.row.site) {
            case vector_mark_site_end:
                return corner->entering;
            case vector_mark_site_start:
                return corner->leaving;
            case vector_mark_site_side:
            case vector_mark_site_outer:
            case vector_mark_site_inner:
            case vector_mark_site_branch:
            case vector_mark_site_turning:
                return rotated(corner->entering, corner->angle * 0.5);
            }
        };
        result.tangent = corner != corners.end() && std::is_eq(corner->along <=> along) ? packed(bisector()) : result.tangent;
        return result;
    }

    auto side() const -> std::vector<Interval> {
        const auto& row = brush.row;
        const auto length = end - start;
        const auto once = row.fit == vector_mark_fit_once;
        auto knots = brush.stations
                     | std::views::transform([&](const vector_pattern_station& s) { return double{s.position} * line.get().whole(); })
                     | std::views::filter([&](double at) { return at > start && at < end; });
        std::vector<double> points{start};
        points.append_range(knots);
        points.push_back(end);
        const auto spacing = points | std::views::transform([&](double at) { return brush.at(at / line.get().whole()).spacing; }) | std::ranges::to<std::vector>();
        const auto spans = std::views::indices(points.size() - 1UZ) | std::views::transform([&](std::size_t segment) {
            const auto [low, high] = std::minmax(spacing[segment], spacing[segment + 1UZ]);
            const auto frequency = [&] { return high > low ? std::log1p((high - low) / low) / (high - low) : 1 / low; };
            return low > 0 ? (points[segment + 1UZ] - points[segment]) * frequency() : 0.0;
        }) | std::ranges::to<std::vector>();
        const auto phase = totals(spans);
        const auto steps = phase.back();
        const auto locate = [&](double index) {
            const auto inside = [&] {
                const auto segment = static_cast<std::size_t>(std::ranges::upper_bound(phase, index) - phase.begin() - 1);
                const auto rate = (spacing[segment + 1UZ] - spacing[segment]) / (points[segment + 1UZ] - points[segment]);
                const auto delta = index - phase[segment];
                return points[segment] + spacing[segment] * (std::is_eq(rate <=> 0.0) ? delta : std::expm1(rate * delta) / rate);
            };
            return index <= 0 ? start : index >= steps ? end : inside();
        };
        const auto fit = row.fit != vector_mark_fit_spaced;
        const auto repeats = fit ? std::max(std::round(steps), 1.0) : std::floor(steps);
        const auto offset = [&] {
            switch (row.origin) {
            case vector_mark_origin_start:
                return 0.0;
            case vector_mark_origin_middle:
                return 0.5;
            case vector_mark_origin_end:
                return 1.0;
            }
        };
        const auto size = once ? 1.0 : steps <= 0 ? 0.0 : fit ? repeats : wraps ? std::ceil(steps) : repeats + 1;
        return std::views::indices(static_cast<std::size_t>(std::min(size, double{vector_curve_limit}))) | std::views::transform([&](std::size_t index) {
            const auto step = static_cast<double>(index);
            const auto low = fit && !once ? locate(step * steps / repeats) : start;
            const auto high = fit && !once ? locate((step + 1) * steps / repeats) : end;
            const auto at = fit ? std::midpoint(low, high) : locate(step + (wraps ? 0.0 : offset() * (steps - repeats)));
            return Interval{.first = start, .last = end, .at = at, .extent = once ? length : row.fit == vector_mark_fit_stretch ? high - low : 0};
        }) | std::ranges::to<std::vector>();
    }

    auto turns() const -> std::vector<Interval> {
        constexpr auto divisions = 32;
        const auto angle = double{brush.row.angle};
        const auto boundary = [&](double at) { return static_cast<std::size_t>(std::ranges::lower_bound(line.get().distances, at) - line.get().distances.begin()); };
        const auto trace = std::views::iota(boundary(start), boundary(end))
                           | std::views::transform([&](std::size_t index) {
                                 return std::views::indices(divisions + 1) | std::views::transform([&, index](int step) {
                                     const auto& curve = line.get().curves[index];
                                     const auto t = static_cast<double>(step) / divisions;
                                     return std::pair{line.get().distances[index] + curve.length_to(t), heading_of(curve, t)};
                                 });
                             })
                           | std::views::join
                           | std::ranges::to<std::vector>();
        const auto increments =
            trace | std::views::adjacent_transform<2>([](const auto& before, const auto& after) static { return std::abs(turn_of(before.second, after.second)); }) | std::ranges::to<std::vector>();
        const auto angles = totals(increments);
        const auto count = angle > 0 ? static_cast<std::size_t>(std::min(std::floor(angles.back() / angle), double{vector_curve_limit})) : 0UZ;
        return std::views::indices(count) | std::views::transform([&](std::size_t index) {
            const auto turn = angle * (static_cast<double>(index) + 1);
            const auto last = std::min(static_cast<std::size_t>(std::ranges::lower_bound(angles, turn) - angles.begin()), angles.size() - 1UZ);
            const auto at = std::lerp(trace[last - 1UZ].first, trace[last].first, (turn - angles[last - 1UZ]) / increments[last - 1UZ]);
            return Interval{.first = start, .last = end, .at = at};
        }) | std::ranges::to<std::vector>();
    }

    auto marks() const -> std::vector<Interval> {
        const auto site = brush.row.site;
        const auto single = [&](double at) { return Interval{.first = start, .last = end, .at = at}; };
        switch (site) {
        case vector_mark_site_side:
            return side();
        case vector_mark_site_start:
            return wraps ? std::vector<Interval>{} : std::vector{single(start)};
        case vector_mark_site_end:
            return wraps ? std::vector<Interval>{} : std::vector{single(end)};
        case vector_mark_site_branch:
            return brush.stations | std::views::filter([](const vector_pattern_station& s) static { return s.branch != 0U; }) | std::views::transform([&](const vector_pattern_station& s) {
                return single(double{s.position} * line.get().whole());
            }) | std::views::filter([&](const Interval& piece) {
                return piece.at >= start && (piece.at < end || (!line.get().closed && piece.at >= line.get().whole() && end >= line.get().whole()));
            }) | std::ranges::to<std::vector>();
        case vector_mark_site_outer:
        case vector_mark_site_inner:
            return corners
                   | std::views::filter([&](const Corner& corner) { return corner.along >= start && corner.along < end && (corner.angle < 0) == (site == vector_mark_site_outer); })
                   | std::views::transform([&](const Corner& corner) { return single(corner.along); })
                   | std::ranges::to<std::vector>();
        case vector_mark_site_turning:
            return turns();
        }
        return {};
    }
};

auto along(const vector_paths& paths, const Brush& brush, auto draw) -> void {
    const auto outlines = outlined(paths);
    std::ranges::for_each(std::views::indices(outlines.contours.size()), [&](std::size_t index) {
        const Measured_contour line{outlines, outlines.contours[index]};
        const auto corners = std::views::indices(line.curves.size()) | std::views::drop(line.closed ? 0 : 1) | std::views::transform([&](std::size_t curve) {
            const auto incoming = heading_of(line.curves[curve == 0UZ ? line.curves.size() - 1UZ : curve - 1UZ], 1);
            const auto outgoing = heading_of(line.curves[curve], 0);
            const auto angle = turn_of(incoming, outgoing);
            return Corner{.along = line.distances[curve], .entering = incoming, .leaving = outgoing, .angle = angle, .split = brush.row.restart != 0U || std::abs(angle) > std::numbers::pi * 0.75};
        }) | std::views::filter([](const Corner& corner) static {
            return std::abs(corner.angle) > 0x1p-12;
        }) | std::ranges::to<std::vector>();
        std::vector<double> cuts{0};
        cuts.append_range(corners | std::views::filter(&Corner::split) | std::views::transform(&Corner::along));
        cuts.push_back(line.whole());
        std::ranges::for_each(cuts | std::views::adjacent<2>, [&](const auto& interval) {
            const auto [start, end] = interval;
            const Run run{.line = line, .corners = corners, .brush = brush, .start = start, .end = end, .contour = static_cast<std::uint32_t>(index), .wraps = line.closed && cuts.size() == 2UZ};
            const auto pieces = end > start ? run.marks() : std::vector<Interval>{};
            std::ranges::for_each(std::views::indices(pieces.size()), [&](std::size_t number) { draw(run, pieces[number], number); });
        });
    });
}

struct Figure {
    std::span<const vector_contour> contours;
    Box bounds;

    auto length() const -> double { return bounds.high.x - bounds.low.x; }
};

struct Stamp {
    Run run;
    Figure figure;
    Interval interval;
    vector_mark anchor;
    double width;
    double offset;
    double angle;
    double reflection;
    double tolerance;

    auto along_axis(double x) const -> double {
        const auto length = figure.length();
        const auto stretch = run.brush.row.stretch;
        const auto first = stretch.y > stretch.x ? double{stretch.x} : 0;
        const auto last = stretch.y > stretch.x ? double{stretch.y} : 1;
        const auto fitted = [&] {
            const auto part = (x - figure.bounds.low.x) / length;
            const auto center = std::clamp((part - first) / (last - first), 0.0, 1.0);
            const auto fixed = (1 - (last - first)) * length;
            const auto scale = fixed > 0 ? std::min(width, interval.extent / fixed) : width;
            return (part - 0.5) * length * scale + (center - 0.5) * (interval.extent - length * scale);
        };
        return interval.extent > 0 && length > 0 ? fitted() : x * width;
    }

    auto inside() const -> bool {
        const auto bounds = figure.bounds;
        const auto reach = [&](double x, double y) { return rotated(simd_double2{along_axis(x), y * width * reflection}, angle).x; };
        const auto [low, high] =
            std::ranges::minmax(std::array{reach(bounds.low.x, bounds.low.y), reach(bounds.low.x, bounds.high.y), reach(bounds.high.x, bounds.low.y), reach(bounds.high.x, bounds.high.y)});
        return run.wraps || run.brush.row.whole == 0U || (interval.at + low >= interval.first && interval.at + high <= interval.last);
    }

    auto corner(const Corner& bend, double delta, double across) const -> simd_double2 {
        const auto way = unit(bend.entering + bend.leaving);
        const auto middle = run.line.get().point(bend.along);
        const auto miter = across / simd_dot(way, bend.entering);
        const auto back = std::abs(miter * simd_dot(right_of(way), bend.entering));
        const auto part = back > 0 ? std::clamp(0.5 + 0.5 * delta / back, 0.0, 1.0) : 0.5;
        const auto entering = right_of(bend.entering);
        const auto leaving = right_of(bend.leaving);
        const auto ahead = delta < 0 ? bend.entering : bend.leaving;
        const auto joint = middle + right_of(way) * miter;
        const auto inner = across * bend.angle > 0;
        const auto tip = inner ? joint : middle + across * right_of(ahead);
        const auto edge = middle + ahead * delta + across * right_of(ahead);
        const auto outer = [&] {
            switch (run.brush.row.join) {
            case vector_join_miter:
                return joint + (edge - joint) * (std::abs(delta) / back);
            case vector_join_round:
                return middle + across * rotated(entering, part * bend.angle);
            case vector_join_bevel:
                return middle + across * (entering + (leaving - entering) * part);
            }
            return tip;
        };
        return inner || back <= 0 ? tip : outer();
    }

    auto bent(double along, double across) const -> simd_double2 {
        const auto distance = run.distance(along);
        const auto place = [&](double at) { return run.line.get().at(run.distance(at), run.contour); };
        const auto near = std::ranges::lower_bound(run.corners, distance, std::ranges::less{}, &Corner::along);
        const auto index = static_cast<std::size_t>(near - run.corners.begin());
        const auto count = run.corners.size();
        const std::array candidates{index < count ? index : run.wraps ? 0UZ : count, index > 0UZ ? index - 1UZ : run.wraps && count > 0UZ ? count - 1UZ : count};
        const auto delta = [&](const Corner& bend) { return run.wraps ? std::remainder(distance - bend.along, run.line.get().whole()) : distance - bend.along; };
        const auto joined = std::ranges::find_if(candidates, [&](std::size_t candidate) {
            return candidate < count && !run.corners[candidate].split && std::abs(delta(run.corners[candidate])) <= std::abs(across * std::tan(0.5 * run.corners[candidate].angle));
        });
        const auto curved = [&] {
            const auto here = place(distance);
            const auto stride = std::min(run.line.get().whole() * 0.01, std::max(tolerance, width * 0.01));
            const auto low = run.wraps ? distance - stride : std::max(run.start, distance - stride);
            const auto high = run.wraps ? distance + stride : std::min(run.end, distance + stride);
            const auto curvature = turn_of(wide(place(low).tangent), wide(place(high).tangent)) / (high - low);
            const auto bend = across * curvature;
            const auto shift = bend < 0.5 ? 2 * across / (1 + std::sqrt(1 - 2 * bend)) : 1 / curvature;
            const auto tangent = !run.wraps && distance >= run.end ? wide(place(std::nextafter(run.end, run.start)).tangent) : wide(here.tangent);
            return wide(here.place) + right_of(tangent) * shift;
        };
        return joined == candidates.end() ? curved() : corner(run.corners[*joined], delta(run.corners[*joined]), across);
    }

    auto map(simd_double2 at) const -> simd_double2 {
        const auto local = rotated(simd_double2{along_axis(at.x), at.y * width * reflection}, angle);
        const auto& row = run.brush.row;
        const auto tangent = wide(anchor.tangent);
        const auto rigid = [&] {
            const auto axis = row.form == vector_mark_form_upright ? simd_double2{1, 0} : tangent;
            const auto up = wide(row.up);
            const auto way = simd_dot(right_of(rotated(axis, angle)), up) > 0 ? -axis : axis;
            return wide(anchor.place) + offset * right_of(tangent) + local.x * way + local.y * right_of(way);
        };
        return row.form == vector_mark_form_bent ? bent(interval.at + local.x, offset + local.y) : rigid();
    }

    auto trace(std::vector<packed_float2>& points, const Cubic& curve, double start, double end, simd_double2 from, simd_double2 to, int left) const -> void {
        const auto middle = std::midpoint(start, end);
        const auto mid = map(curve.at(middle));
        const auto off = [&](double t) { return simd_distance(map(curve.at(std::lerp(start, end, t))), from + (to - from) * t); };
        const auto divide = [&] {
            trace(points, curve, start, middle, from, mid, left - 1);
            trace(points, curve, middle, end, mid, to, left - 1);
        };
        left > 0 && (simd_distance(mid, 0.5 * (from + to)) > tolerance || off(0.25) > tolerance || off(0.75) > tolerance) ? divide() : points.push_back(packed(to));
    }

    auto draw(Path_record& made, const Outlined_paths& art) const -> void {
        std::ranges::for_each(figure.contours | std::views::filter([](const vector_contour& contour) static { return contour.curve_count > 0U; }), [&](const vector_contour& contour) {
            const auto curves = std::span{art.curves}.subspan(contour.first_curve, contour.curve_count);
            std::vector<packed_float2> points{packed(map(wide(curves.front().start)))};
            std::ranges::for_each(curves, [&](const vector_curve& piece) { trace(points, Cubic::of(piece), 0, 1, map(wide(piece.start)), map(wide(piece.end)), 14); });
            const auto closed = contour.closed != 0U;
            std::ranges::reverse(std::span{points}.first(reflection < 0 && closed ? points.size() : 0UZ));
            made.polyline(points, closed);
        });
    }
};

auto printed(const vector_paths& paths, const vector_paths& figures, const Brush& brush) -> Path_record {
    const auto art = outlined(figures);
    const auto alternatives = std::views::indices(figures.path_count) | std::views::transform([&](std::size_t index) {
        const auto first = art.before[index];
        const auto contours = std::span{art.contours}.subspan(first, art.before[index + 1UZ] - first);
        const auto bounds = std::ranges::fold_left(
            contours, Box{}, [&](const Box& box, const vector_contour& part) { return box.joined(Box::around(std::span{art.curves}.subspan(part.first_curve, part.curve_count))); });
        return Figure{.contours = contours, .bounds = bounds};
    }) | std::views::filter([](const Figure& figure) static {
        return !figure.bounds.empty();
    }) | std::ranges::to<std::vector>();
    Path_record made{};
    const auto& row = brush.row;
    const auto one = row.separate == 0U && row.crossing == vector_mark_crossing_higher;
    along(paths, brush, [&](const Run& run, const Interval& interval, std::size_t index) {
        const auto values = brush.at(interval.at / run.line.get().whole());
        const auto best = std::ranges::min_element(alternatives, std::ranges::less{}, [&](const Figure& figure) { return std::abs(values.size * figure.length() - (run.end - run.start)); });
        const auto flip = index % 2UZ != 0UZ;
        const auto draw = [&](const Figure& figure) {
            const auto at = run.mark(interval.at);
            const Stamp stamp{
                .run = run,
                .figure = figure,
                .interval = interval,
                .anchor = at,
                .width = values.size,
                .offset = flip && row.alternate != 0U ? -values.scatter : values.scatter,
                .angle = values.turn,
                .reflection = flip && row.mirror != 0U ? -1.0 : 1.0,
                .tolerance = row.flatness > 0 ? double{row.flatness} : values.size / 256
            };
            std::ranges::for_each(std::views::repeat(stamp, stamp.inside() ? 1 : 0), [&](const Stamp& held) {
                const auto before = made.verbs.size();
                held.draw(made, art);
                std::ranges::for_each(std::views::repeat(before, one ? 0 : 1), [&](std::size_t start) { made.finish(start, seed_at(at.place)); });
            });
        };
        std::ranges::for_each(std::ranges::subrange(best, alternatives.end()) | std::views::take(values.size > 0 ? 1 : 0), draw);
    });
    std::ranges::for_each(std::views::repeat(0UZ, one ? 1 : 0), [&](std::size_t first) { made.finish(first, 0U); });
    return made;
}

}

// --- [INTERFACE]

extern "C" auto vector_marks(vector_paths paths, vector_pattern pattern, const vector_pattern_station* _Nullable stations, std::size_t count, vector_mark* _Nullable marks) noexcept -> std::size_t {
    return scheduling::contain([&] -> std::expected<std::size_t, scheduling::Failure> {
        const Brush brush{.row = pattern, .stations = data::outcomes::borrowed(stations, count)};
        std::size_t placed{};
        along(paths, brush, [&](const Run& run, const Interval& interval, std::size_t index) {
            std::ranges::for_each(data::outcomes::borrowed(marks, placed + 1UZ) | std::views::drop(static_cast<std::ptrdiff_t>(placed)), [&](vector_mark& mark) {
                mark = run.mark(interval.at);
                const auto reading = brush.at(interval.at / run.line.get().whole());
                const auto direction = pattern.alternate != 0U && index % 2UZ != 0UZ ? -1.0 : 1.0;
                mark.place = packed(wide(mark.place) + direction * reading.scatter * right_of(wide(mark.tangent)));
                mark.tangent = packed(rotated(wide(mark.tangent), reading.turn));
            });
            ++placed;
        });
        return placed;
    }).value_or(0UZ);
}

extern "C" auto vector_paths_pattern(const vector_paths* paths,
    const vector_paths* figures,
    const vector_pattern* pattern,
    const vector_pattern_station* _Nullable stations,
    std::size_t count,
    void* _Nullable storage,
    std::size_t size,
    scheduling_refusal* _Nullable refusal) noexcept -> std::size_t {
    return scheduling::stated(
        [&] {
            return scheduling::every(traceable(*paths), traceable(*figures), scheduling::within("width", pattern->width, scheduling::least_normal, scheduling::greatest_finite)).transform([&] {
                return printed(*paths, *figures, {.row = *pattern, .stations = data::outcomes::borrowed(stations, count)});
            });
        },
        storage,
        size,
        refusal);
}

}

#pragma clang assume_nonnull end
