#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <memory>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/display/lists.h"
#include "rhino/display/lists.hpp"
#include "rhino/runtime/decoding.hpp"

namespace rasm::rhino::display {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t cull_chords = 64U;
constexpr double label_clearance = 16.0;
constexpr double rank_emergence = 0.5;
constexpr double align_limit = 0.5;

// --- [MODELS] --------------------------------------------------------------------------

struct Track {
    std::unique_ptr<ON_Curve> built;
    std::reference_wrapper<const ON_Curve> curve;
    ON_Interval range;
    bool by_length;
    bool logarithmic;
    bool closed;
};

struct RulerFrame {
    ON_3dPoint point;
    ON_3dPoint screen;
    ON_3dVector facing;
    ON_2dVector along;
    ON_2dVector left;
    double pixel;
    double foreshortening;
};

struct Tick {
    double value;
    double length;
    bool fixed{};
};

struct Major {
    double value;
    double index;
};

struct Rank {
    std::reference_wrapper<const RasmRhinoGraduation> graduation;
    std::vector<double> values;
    std::vector<double> parameters;
    std::vector<ON_2dPoint> screen;
    std::vector<Run> runs;
    double spacing;
};

struct RulerContext {
    std::reference_wrapper<const List> list;
    std::reference_wrapper<const Track> track;
    std::reference_wrapper<const View> view;
    std::reference_wrapper<const RasmRhinoRuler> ruler;
    std::reference_wrapper<const ON_Font> font;
    std::optional<ON_Plane> plane;
    ON_Interval drawn;
    ON_Interval visible;
    double height;
    double tracking;
    double gap;
    double spacing;
    double length;
    double dpi;
    RasmRhinoStyleFlags flags;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TRACKS]

auto track_of(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoRail& rail) -> std::optional<Track> {
    std::unique_ptr<ON_Curve> built = rail.places.count != 0U ? curve_of(list, evaluation, part, rail.places, rail.degree, 0U, Source::Current) : nullptr;
    const ON_Curve* const curve = rail.places.count != 0U ? built.get() : &cast<ON_Curve>(list.rows.geometries[rail.geometry])->get();
    if (curve == nullptr) {
        return std::nullopt;
    }
    return Track{
        .built = std::move(built),
        .curve = *curve,
        .range = ON_Interval{evaluate(list, evaluation, part, rail.from), evaluate(list, evaluation, part, rail.to)},
        .by_length = has_flag(rail.flags, RasmRhinoRailFlagBitsByLength),
        .logarithmic = has_flag(rail.flags, RasmRhinoRailFlagBitsLogarithmic),
        .closed = curve->IsClosed(),
    };
}

auto within_turn(const Track& track, double first, double value) -> bool {
    return !track.closed || std::fabs(fraction_of(track.range, track.logarithmic, value) - fraction_of(track.range, track.logarithmic, first)) < 1.0 - ON_SQRT_EPSILON;
}

auto parameters_of(const Track& track, std::span<const double> values) -> std::vector<double> {
    const ON_Curve& curve = track.curve;
    const ON_Interval domain = curve.Domain();
    const auto fraction = [&track](double value) {
        const double raw = fraction_of(track.range, track.logarithmic, value);
        return !ON_IsValid(raw) ? ON_DBL_QNAN : track.closed ? raw - std::floor(raw) : std::clamp(raw, 0.0, 1.0);
    };
    if (!track.by_length) {
        return values | std::views::transform(fraction) | std::views::transform([&domain](double at) { return std::isfinite(at) ? domain.ParameterAt(at) : ON_DBL_QNAN; })
               | std::ranges::to<std::vector>();
    }
    const std::vector<double> normalized = values | std::views::transform(fraction) | std::ranges::to<std::vector>();
    std::vector<std::size_t> order =
        std::views::indices(normalized.size()) | std::views::filter([&normalized](std::size_t index) { return std::isfinite(normalized[index]); }) | std::ranges::to<std::vector>();
    std::ranges::sort(order, {}, [&normalized](std::size_t index) { return normalized[index]; });
    const std::vector<double> lengths = order | std::views::transform([&normalized](std::size_t index) { return normalized[index]; }) | std::ranges::to<std::vector>();
    std::vector<double> found(order.size(), ON_DBL_QNAN);
    std::vector<double> parameters(normalized.size(), ON_DBL_QNAN);
    if (!order.empty() && curve.GetNormalizedArcLengthPoints(static_cast<int>(order.size()), lengths.data(), found.data())) {
        for (const auto [index, parameter] : std::views::zip(order, found)) {
            parameters[index] = parameter;
        }
    }
    return parameters;
}

auto points_at(const Track& track, std::span<const double> parameters) -> std::vector<ON_3dPoint> {
    const ON_Curve& curve = track.curve;
    return parameters | std::views::transform([&curve](double parameter) { return std::isfinite(parameter) ? curve.PointAt(parameter) : ON_3dPoint::UnsetPoint; }) | std::ranges::to<std::vector>();
}

// --- [VIEWS]

auto accumulate(ON_SHA1& sha1, const Evaluation& evaluation, const View& view) -> void {
    sha1.AccumulateSubHash(evaluation.projection);
    sha1.AccumulateTransformation(view.device);
    sha1.AccumulateInteger32(view.port.left);
    sha1.AccumulateInteger32(view.port.top);
    sha1.AccumulateInteger32(view.port.right);
    sha1.AccumulateInteger32(view.port.bottom);
    sha1.AccumulateDouble(evaluation.dpi);
}

auto screen_of(const View& view, const ON_3dPoint& point) -> std::optional<ON_3dPoint> {
    if (!point.IsValid()) {
        return std::nullopt;
    }
    const ON_4dPoint clip = view.device * ON_4dPoint{point.x, point.y, point.z, 1.0};
    return clip.w > 0.0 ? std::optional{ON_3dPoint{clip}} : std::nullopt;
}

auto flat_of(const View& view, const ON_3dPoint& point) -> ON_2dPoint {
    return screen_of(view, point).transform([](const ON_3dPoint& screen) { return ON_2dPoint{screen}; }).value_or(ON_2dPoint::UnsetPoint);
}

auto pixel_of(const View& view, const ON_3dPoint& point, const ON_3dPoint& screen) -> double { return (view.local * ON_3dPoint{screen.x + 1.0, screen.y, screen.z}).DistanceTo(point); }

auto projected_length(const View& view, std::span<const ON_3dPoint> points) -> double {
    return std::ranges::fold_left(points | std::views::pairwise, 0.0, [&view](double length, const auto& chord) {
        const auto& [from, to] = chord;
        const ON_2dPoint start = flat_of(view, from);
        const ON_2dPoint end = flat_of(view, to);
        return start.IsValid() && end.IsValid() ? length + start.DistanceTo(end) : length;
    });
}

auto visible_of(std::span<const ON_3dPoint> points, const CRhinoDisplayPipeline& pipeline) -> std::optional<ON_Interval> {
    const std::size_t chords = points.size() - 1U;
    const auto every = std::views::indices(chords);
    const auto seen = [&](std::size_t chord) {
        ON_BoundingBox box;
        return points[chord].IsValid() && points[chord + 1U].IsValid() && box.Set(points[chord], false) && box.Set(points[chord + 1U], true) && pipeline.IsVisible(box);
    };
    const auto first = std::ranges::find_if(every, seen);
    const auto last = std::ranges::find_if(every | std::views::reverse, seen);
    return first == every.end() ? std::nullopt
                                : std::optional{ON_Interval{static_cast<double>(*first == 0U ? std::size_t{0} : *first - 1U) / static_cast<double>(chords),
                                                            static_cast<double>(std::min(*last + 2U, chords)) / static_cast<double>(chords)}};
}

// --- [STROKES]

auto sides_of(const View& view, const ON_3dPoint& point) -> std::array<double, 5> {
    const ON_4dPoint clip = view.device * ON_4dPoint{point.x, point.y, point.z, 1.0};
    return {clip.w - ON_ZERO_TOLERANCE, clip.x - (view.port.left * clip.w), (view.port.right * clip.w) - clip.x, clip.y - (view.port.top * clip.w), (view.port.bottom * clip.w) - clip.y};
}

auto clip_interval_of(std::span<const double> start, std::span<const double> end) -> std::optional<ON_Interval> {
    const ON_Interval kept = std::ranges::fold_left(std::views::zip(start, end), ON_Interval::ZeroToOne, [](const ON_Interval& held, const auto& sides) {
        const auto [from, to] = sides;
        const double crossing = from / (from - to);
        return ON_Interval{from < 0.0 ? std::max(held[0], crossing) : held[0], to < 0.0 ? std::min(held[1], crossing) : held[1]};
    });
    return kept.IsIncreasing() ? std::optional{kept} : std::nullopt;
}

auto append_stroke(const View& view, std::span<const ON_3dPoint> polyline, double on, double off, double phase, std::vector<ON_Line>& lines) -> void {
    const double period = on + off;
    for (const auto [from, to] : polyline | std::views::pairwise) {
        const std::array<double, 5> start = sides_of(view, from);
        const std::array<double, 5> end = sides_of(view, to);
        const std::optional<ON_Interval> ahead = clip_interval_of(std::span{start}.first<1>(), std::span{end}.first<1>());
        const std::optional<ON_Interval> shown = clip_interval_of(start, end);
        const auto at = [&](double along) { return screen_of(view, from + ((to - from) * along)).value_or(ON_3dPoint::UnsetPoint); };
        if (shown && ahead) {
            const ON_Line crossing{at(shown->Min()), at(shown->Max())};
            const double length = ON_2dPoint{crossing.from}.DistanceTo(crossing.to);
            const double offset = std::fmod(phase + ON_2dPoint{at(ahead->Min())}.DistanceTo(crossing.from), period);
            lines.append_range(std::views::indices(static_cast<std::size_t>(std::ceil((length + offset) / period))) | std::views::transform([&](std::size_t dash) {
                                   const double begin = (static_cast<double>(dash) * period) - offset;
                                   return ON_Interval{std::max(begin, 0.0), std::min(begin + on, length)};
                               })
                               | std::views::filter([](const ON_Interval& inked) { return inked.IsIncreasing(); }) | std::views::transform([&](const ON_Interval& inked) {
                                     return ON_Line{view.local * crossing.PointAt(inked[0] / length), view.local * crossing.PointAt(inked[1] / length)};
                                 }));
        }
        phase += ahead ? ON_2dPoint{at(ahead->Min())}.DistanceTo(at(ahead->Max())) : 0.0;
    }
}

auto dash(const View& view, const CRhinoDisplayPipeline& pipeline, const ON_Curve& curve, double on, double off, std::vector<ON_Line>& lines) -> void {
    const ON_Interval domain = curve.Domain();
    const std::vector<ON_3dPoint> chords = std::views::indices(cull_chords + 1U)
                                           | std::views::transform([&](std::size_t chord) { return curve.PointAt(domain.ParameterAt(static_cast<double>(chord) / static_cast<double>(cull_chords))); })
                                           | std::ranges::to<std::vector>();
    const std::optional<ON_Interval> seen = visible_of(chords, pipeline);
    if (!seen) {
        return;
    }
    ON_Interval drawn = domain.ParameterAt(*seen);
    const double pixel =
        std::ranges::min(std::array{0.0, 0.5, 1.0} | std::views::transform([&](double fraction) {
                             const ON_3dPoint point = curve.PointAt(drawn.ParameterAt(fraction));
                             return screen_of(view, point).transform([&](const ON_3dPoint& screen) { return pixel_of(view, point, screen); }).value_or(std::numeric_limits<double>::infinity());
                         }));
    ON_PolylineCurve polyline;
    if (std::isfinite(pixel) && RhinoConvertCurveToPolyline(curve, 0, 0, std::numbers::pi / 90.0, 0.0, 0.0, 0.25 * pixel, 0.0, 0.0, polyline, true, &drawn)) {
        const auto skipped = static_cast<std::size_t>(std::lround(seen->Min() * static_cast<double>(cull_chords)));
        append_stroke(view,
                      elements_of(polyline.m_pline.Array(), polyline.m_pline.UnsignedCount()).value_or(std::span<const ON_3dPoint>{}),
                      on,
                      off,
                      projected_length(view, std::span{chords}.first(skipped + 1U)),
                      lines);
    }
}

auto dash_strokes(const List& list, const Evaluation& evaluation, std::uint32_t primitive, const Look& look, const View& view, const CRhinoDisplayPipeline& pipeline, Marks& marks) -> void {
    const double on = static_cast<double>(look.dash_on) * evaluation.dpi;
    const double off = static_cast<double>(look.dash_off) * evaluation.dpi;
    if (!(on > 0.0)) {
        return;
    }
    ON_SHA1 sha1;
    sha1.AccumulateUnsigned64(list.defined);
    if (const std::optional<std::uint64_t>& built = evaluation.built[primitive].digest) {
        sha1.AccumulateUnsigned64(*built);
    }
    accumulate(sha1, evaluation, view);
    sha1.AccumulateDouble(on);
    sha1.AccumulateDouble(off);
    if (const std::uint64_t digest = digest_of(sha1); digest != marks.dashed) {
        marks.dashes.clear();
        marks.dashed = digest;
        for (const Stroke& stroke : evaluation.built[primitive].strokes) {
            dash(view, pipeline, *stroke.curve, on, off, marks.dashes);
        }
    }
}

// --- [RANKS]

auto inside(const ON_4iRect& port, const ON_2dPoint& point) noexcept -> bool { return point.x >= port.left && point.x <= port.right && point.y >= port.top && point.y <= port.bottom; }

auto fits(std::span<const ON_2dPoint> screen, const ON_4iRect& port, double spacing) -> bool {
    return std::ranges::all_of(screen | std::views::pairwise, [&port, spacing](const auto& pair) {
        const auto& [from, to] = pair;
        return !inside(port, from) || !inside(port, to) || from.DistanceTo(to) >= spacing;
    });
}

auto fade_of(std::span<const ON_2dPoint> screen, std::size_t index, const ON_4iRect& port, double spacing) -> double {
    const auto room = [&](std::size_t neighbor) { return neighbor < screen.size() && inside(port, screen[neighbor]) ? screen[index].DistanceTo(screen[neighbor]) : spacing; };
    return std::clamp(((std::min(index == 0U ? spacing : room(index - 1U), room(index + 1U)) / spacing) - rank_emergence) / (1.0 - rank_emergence), 0.0, 1.0);
}

auto is_crowded(std::span<const ON_2dPoint> screen, std::size_t index, double length) -> bool {
    const auto close = [&](std::size_t neighbor) { return neighbor < screen.size() && screen[index].DistanceTo(screen[neighbor]) < length; };
    return (index > 0U && close(index - 1U)) || close(index + 1U);
}

auto rank_of(const RulerContext& context, const RasmRhinoGraduation& graduation, std::span<const double> marked) -> std::optional<Rank> {
    const bool regular = graduation.marks.count == 0U;
    const double step = graduation.step;
    const double first = regular ? std::ceil((context.visible.Min() / step) - ON_SQRT_EPSILON) : 0.0;
    const double count = regular ? std::floor((context.visible.Max() / step) + ON_SQRT_EPSILON) - first + 1.0
                                 : static_cast<double>(std::ranges::count_if(marked, [&context](double mark) { return context.visible.Includes(mark); }));
    if (!(count <= (context.length / context.spacing) + 2.0)) {
        return std::nullopt;
    }
    std::vector<Major> majors =
        regular ? std::views::indices(static_cast<std::size_t>(std::max(count, 0.0))) | std::views::transform([&](std::size_t index) {
                      const double value = (first + static_cast<double>(index)) * step;
                      return Major{.value = value, .index = std::round((value - context.track.get().range[0]) / step)};
                  }) | std::ranges::to<std::vector>()
                : std::views::zip_transform([](std::size_t index, double value) { return Major{.value = value, .index = static_cast<double>(index)}; }, std::views::indices(marked.size()), marked)
                      | std::views::filter([&context](const Major& major) { return context.visible.Includes(major.value); }) | std::ranges::to<std::vector>();
    std::ranges::sort(majors, {}, &Major::value);
    const double opening = majors.empty() ? 0.0 : majors.front().value;
    std::erase_if(majors, [&](const Major& major) { return !within_turn(context.track, opening, major.value); });
    std::vector<double> values = majors | std::views::transform(&Major::value) | std::ranges::to<std::vector>();
    std::vector<double> parameters = parameters_of(context.track, values);
    std::vector<ON_2dPoint> screen =
        points_at(context.track, parameters) | std::views::transform([&context](const ON_3dPoint& point) { return flat_of(context.view, point); }) | std::ranges::to<std::vector>();
    std::vector<Run> runs =
        has_flag(context.ruler.get().flags, RasmRhinoRulerFlagBitsLabels)
            ? majors | std::views::transform([&](const Major& major) {
                  return measure(tick_label_of(context.list, graduation, major.value, major.index, context.view.get().document), context.font, context.height, context.tracking, context.flags);
              }) | std::ranges::to<std::vector>()
            : std::vector<Run>{};
    const double spacing = runs.empty()
                               ? context.spacing
                               : std::max(context.spacing, std::ranges::max(runs | std::views::transform([](const Run& run) { return run.max.x - run.min.x; })) + (label_clearance * context.dpi));
    return Rank{.graduation = graduation, .values = std::move(values), .parameters = std::move(parameters), .screen = std::move(screen), .runs = std::move(runs), .spacing = spacing};
}

// --- [TICKS]

auto across_of(const RulerContext& context, double parameter) -> std::optional<RulerFrame> {
    const ON_Curve& curve = context.track.get().curve;
    ON_3dPoint point;
    ON_3dVector tangent;
    if (!std::isfinite(parameter) || !curve.EvTangent(parameter, point, tangent)) {
        return std::nullopt;
    }
    ON_Plane frame;
    const ON_3dVector facing = context.plane                                                                                               ? ON_CrossProduct(context.plane->zaxis, tangent).UnitVector()
                               : has_flag(context.ruler.get().flags, RasmRhinoRulerFlagBitsFacesNormal) && curve.FrameAt(parameter, frame) ? frame.yaxis.UnitVector()
                                                                                                                                           : ON_3dVector::ZeroVector;
    return screen_of(context.view, point).and_then([&](const ON_3dPoint& screen) {
        const double pixel = pixel_of(context.view, point, screen);
        return screen_of(context.view, point + (tangent * pixel)).transform([&](const ON_3dPoint& ahead) {
            const ON_2dVector step{ahead.x - screen.x, ahead.y - screen.y};
            const double foreshortening = step.Length();
            const ON_2dVector along = foreshortening > ON_ZERO_TOLERANCE ? step / foreshortening : ON_2dVector{1.0, 0.0};
            return RulerFrame{
                .point = point,
                .screen = screen,
                .facing = facing,
                .along = along,
                .left = ON_2dVector{along.y, -along.x},
                .pixel = pixel,
                .foreshortening = foreshortening,
            };
        });
    });
}

auto reach_of(const RulerContext& context, const RulerFrame& across, double side, double length) -> ON_3dPoint {
    return across.facing.IsZero() ? context.view.get().local * (across.screen + (across.left * (side * length))) : across.point + (across.facing * (side * length * across.pixel));
}

auto mark_of(const RulerContext& context, const Run& run, std::uint32_t index, double fade, const RulerFrame& across) -> Mark {
    const RasmRhinoRuler& ruler = context.ruler;
    const bool left = has_flag(ruler.flags, RasmRhinoRulerFlagBitsLeft);
    const bool right = has_flag(ruler.flags, RasmRhinoRulerFlagBitsRight);
    const double side = right && !left ? 1.0 : -1.0;
    const double tick = (side < 0.0 ? right : left) ? screen_of(context.view, reach_of(context, across, side, static_cast<double>(ruler.major) * context.dpi))
                                                          .transform([&across](const ON_3dPoint& end) { return ON_2dPoint{end}.DistanceTo(across.screen); })
                                                          .value_or(0.0)
                                                    : 0.0;
    const ON_2dVector flat = across.left * side;
    const ON_2dVector normal = across.facing.IsZero() ? flat
                                                      : screen_of(context.view, across.point + (across.facing * (side * across.pixel)))
                                                            .and_then([&across](const ON_3dPoint& ahead) {
                                                                ON_2dVector toward{ahead.x - across.screen.x, ahead.y - across.screen.y};
                                                                return toward.Unitize() ? std::optional{toward} : std::nullopt;
                                                            })
                                                            .value_or(flat);
    const bool rotated = has_flag(ruler.flags, RasmRhinoRulerFlagBitsAlignedLabels) && across.foreshortening >= align_limit;
    const double heading = std::atan2(-across.along.y, across.along.x);
    const double angle = !rotated ? 0.0 : heading > std::numbers::pi / 2.0 ? heading - std::numbers::pi : heading < -std::numbers::pi / 2.0 ? heading + std::numbers::pi : heading;
    const double width = run.max.x - run.min.x;
    const double height = run.max.y - run.min.y;
    const double extent = rotated ? 0.5 * height : 0.5 * ((width * std::fabs(normal.x)) + (height * std::fabs(normal.y)));
    ON_2dVector middle{0.5 * (run.min.x + run.max.x), -0.5 * (run.min.y + run.max.y)};
    middle.Rotate(-angle);
    return Mark{.at = ON_2dPoint{across.screen} + (normal * (tick + context.gap + extent)) - middle, .angle = angle, .fade = fade, .run = index};
}

auto ticks_of(const RulerContext& context, const Rank& rank) -> std::vector<Tick> {
    const RasmRhinoGraduation& graduation = rank.graduation;
    const RasmRhinoRuler& ruler = context.ruler;
    const double step = graduation.step;
    const double major = static_cast<double>(ruler.major) * context.dpi;
    const auto divisions = static_cast<double>(graduation.divisions);
    const double first = std::floor(context.visible.Min() / step);
    const std::vector<ON_Interval> intervals =
        graduation.marks.count == 0U
            ? std::views::indices(static_cast<std::size_t>(std::floor(context.visible.Max() / step) - first + 1.0)) | std::views::transform([first, step](std::size_t multiple) {
                  const double start = (first + static_cast<double>(multiple)) * step;
                  return ON_Interval{start, start + step};
              }) | std::ranges::to<std::vector>()
            : rank.values | std::views::pairwise_transform([](double from, double to) { return ON_Interval{from, to}; }) | std::ranges::to<std::vector>();
    const double shortest = std::max(static_cast<double>(std::min(ruler.medium, ruler.minor)), 1.0) * context.dpi;
    const bool room = static_cast<double>(intervals.size()) * std::max(divisions - 1.0, 0.0) * shortest <= context.length;
    std::vector<Tick> ticks = rank.values | std::views::transform([major](double value) { return Tick{.value = value, .length = major, .fixed = true}; }) | std::ranges::to<std::vector>();
    ticks.append_range(std::array{context.drawn.Min(), context.drawn.Max()} | std::views::filter([&rank, &context](double end) {
                           return context.visible.Includes(end) && std::ranges::none_of(rank.values, [end](double value) { return equal(value, end); });
                       })
                       | std::views::transform([major](double end) { return Tick{.value = end, .length = major, .fixed = true}; }));
    const std::vector<Tick> divided =
        !room ? std::vector<Tick>{}
              : intervals | std::views::transform([&](const ON_Interval& interval) {
                    return std::views::iota(1U, std::max(graduation.divisions, 1U)) | std::views::transform([&ruler, &context, &graduation, divisions, interval](std::uint32_t part) {
                               return Tick{
                                   .value = interval.ParameterAt(static_cast<double>(part) / divisions),
                                   .length = static_cast<double>(2U * part == graduation.divisions ? ruler.medium : ruler.minor) * context.dpi,
                               };
                           });
                }) | std::views::join
                    | std::views::filter(
                        [&](const Tick& tick) { return context.visible.Includes(tick.value) && std::ranges::none_of(ticks, [&tick](const Tick& held) { return equal(held.value, tick.value); }); })
                    | std::ranges::to<std::vector>();
    ticks.append_range(divided);
    std::ranges::sort(ticks, {}, &Tick::value);
    const double opening = ticks.empty() ? 0.0 : ticks.front().value;
    std::erase_if(ticks, [&](const Tick& tick) { return !within_turn(context.track, opening, tick.value); });
    return ticks;
}

auto rule_ticks(const RulerContext& context, const Rank& rank, Marks& marks) -> void {
    const std::vector<Tick> ticks = ticks_of(context, rank);
    const std::vector<double> values = ticks | std::views::transform(&Tick::value) | std::ranges::to<std::vector>();
    const std::vector<std::optional<RulerFrame>> crossings =
        parameters_of(context.track, values) | std::views::transform([&context](double parameter) { return across_of(context, parameter); }) | std::ranges::to<std::vector>();
    const std::vector<ON_2dPoint> screen = crossings | std::views::transform([](const std::optional<RulerFrame>& across) {
                                               return across.transform([](const RulerFrame& held) { return ON_2dPoint{held.screen}; }).value_or(ON_2dPoint::UnsetPoint);
                                           })
                                           | std::ranges::to<std::vector>();
    const std::array<std::optional<double>, 2> sides{
        has_flag(context.ruler.get().flags, RasmRhinoRulerFlagBitsLeft) ? std::optional{1.0} : std::nullopt,
        has_flag(context.ruler.get().flags, RasmRhinoRulerFlagBitsRight) ? std::optional{-1.0} : std::nullopt,
    };
    for (const auto [index, tick, across] : std::views::zip(std::views::indices(ticks.size()), ticks, crossings)) {
        if (across && (tick.fixed || !is_crowded(screen, index, tick.length))) {
            marks.lines.append_range(sides | std::views::join | std::views::transform([&](double side) { return ON_Line{across->point, reach_of(context, *across, side, tick.length)}; }));
            marks.values.push_back(tick.value);
        }
    }
}

auto rule_labels(const RulerContext& context, const Rank& rank, bool emerging, std::span<const double> covered, Marks& marks) -> void {
    const ON_4iRect& port = context.view.get().port;
    for (const auto [index, value, parameter, run] : std::views::zip(std::views::indices(rank.values.size()), rank.values, rank.parameters, rank.runs)) {
        const double fade = emerging ? fade_of(rank.screen, index, port, rank.spacing) : 1.0;
        const bool shown = fade > 0.0 && inside(port, rank.screen[index]) && std::ranges::none_of(covered, [value](double held) { return equal(held, value); });
        if (const std::optional<RulerFrame> across = shown ? across_of(context, parameter) : std::nullopt) {
            marks.labels.push_back(mark_of(context, run, static_cast<std::uint32_t>(marks.runs.size()), fade, *across));
            marks.runs.push_back(run);
        }
    }
}

auto rule(const List& list, Evaluation& evaluation, std::uint32_t primitive, const CRhinoDisplayPipeline& pipeline, const View& view, Marks& marks) -> void {
    const RasmRhinoRuler& ruler = list.rows.primitives[primitive].data.ruler;
    const RasmRhinoRail& rail = list.rows.rails[ruler.rail];
    const std::uint32_t part = list.rows.owners[primitive];
    const auto value = [&](const RasmRhinoScalar& scalar) { return evaluate(list, evaluation, part, scalar); };
    const std::span<const RasmRhinoGraduation> graduations = slice(list.rows.graduations, ruler.graduations);
    const auto marks_in = [&list](const RasmRhinoGraduation& graduation) { return slice(list.rows.scalars, graduation.marks); };
    const RasmRhinoStyle& lettering = style_of(list, evaluation, ruler.label_style);
    const double drawn_from = value(ruler.drawn_from);
    const double drawn_to = value(ruler.drawn_to);
    const std::array<double, 5> read{
        value(rail.from),
        value(rail.to),
        drawn_from,
        drawn_to,
        value(std::span{lettering.states}[static_cast<std::size_t>(evaluation.placements[part].state)].font_size) * evaluation.dpi,
    };
    ON_SHA1 sha1;
    sha1.AccumulateUnsigned64(list.defined);
    accumulate(sha1, evaluation, view);
    sha1.AccumulateBool(evaluation.dark);
    sha1.AccumulateDoubleArray(read.size(), read.data());
    for (const RasmRhinoScalar& scalar : slice(list.rows.scalars, rail.places)) {
        sha1.AccumulateDouble(value(scalar));
    }
    for (const RasmRhinoScalar& scalar : graduations | std::views::transform(marks_in) | std::views::join) {
        sha1.AccumulateDouble(value(scalar));
    }
    sha1.AccumulateUnsigned32(view.document.transform([](const CRhinoDoc& document) { return document.RuntimeSerialNumber(); }).value_or(0U));
    const std::uint64_t digest = digest_of(sha1);
    if (digest == marks.digest) {
        return;
    }
    marks.lines.clear();
    marks.runs.clear();
    marks.labels.clear();
    marks.values.clear();
    marks.digest = digest;
    const std::optional<Track> track = track_of(list, evaluation, part, rail);
    if (!track) {
        return;
    }
    const ON_Interval drawn{std::min(drawn_from, drawn_to), std::max(drawn_from, drawn_to)};
    const std::vector<double> chord_values = std::views::indices(cull_chords + 1U)
                                             | std::views::transform([&drawn](std::size_t chord) { return drawn.ParameterAt(static_cast<double>(chord) / static_cast<double>(cull_chords)); })
                                             | std::ranges::to<std::vector>();
    const std::vector<ON_3dPoint> chords = points_at(*track, parameters_of(*track, chord_values));
    const std::optional<ON_Interval> seen = visible_of(chords, pipeline);
    if (!seen) {
        return;
    }
    const auto lead = static_cast<std::size_t>(std::lround(seen->Min() * static_cast<double>(cull_chords)));
    const RulerContext context{
        .list = list,
        .track = *track,
        .view = view,
        .ruler = ruler,
        .font = list.rows.fonts[lettering.font].get(),
        .plane = has_flag(ruler.flags, RasmRhinoRulerFlagBitsFacesPlane) ? std::optional{frame_of(ruler.plane)} : std::nullopt,
        .drawn = drawn,
        .visible = drawn.ParameterAt(*seen),
        .height = read[4],
        .tracking = static_cast<double>(lettering.tracking) * evaluation.dpi,
        .gap = static_cast<double>(lettering.gap) * evaluation.dpi,
        .spacing = static_cast<double>(ruler.spacing) * evaluation.dpi,
        .length = projected_length(view, std::span{chords}.subspan(lead, static_cast<std::size_t>(std::lround(seen->Max() * static_cast<double>(cull_chords))) - lead + 1U)),
        .dpi = evaluation.dpi,
        .flags = lettering.flags,
    };
    std::optional<Rank> chosen;
    std::optional<Rank> finer;
    for (const RasmRhinoGraduation& graduation : graduations) {
        std::optional<Rank> rank = rank_of(context, graduation, marks_in(graduation) | std::views::transform(value) | std::ranges::to<std::vector>());
        if (rank && fits(rank->screen, view.port, rank->spacing)) {
            chosen = std::move(rank);
            break;
        }
        if (rank) {
            finer = std::move(rank);
        }
    }
    if (const std::optional<Rank>& ticked = chosen ? chosen : finer) {
        rule_ticks(context, *ticked, marks);
    }
    if (chosen && has_flag(ruler.flags, RasmRhinoRulerFlagBitsLabels)) {
        rule_labels(context, *chosen, false, {}, marks);
        if (finer) {
            rule_labels(context, *finer, true, chosen->values, marks);
        }
    }
}

}

// --- [RULERS]

auto sample(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoRail& rail, std::span<const double> values, std::span<ON_3dPoint> points, std::span<ON_3dVector> tangents)
    -> void {
    const std::optional<Track> track = track_of(list, evaluation, part, rail);
    const std::vector<double> parameters = track ? parameters_of(*track, values) : std::vector<double>(values.size(), ON_DBL_QNAN);
    for (auto&& [parameter, point, tangent] : std::views::zip(parameters, points, tangents)) {
        const bool evaluated = track && std::isfinite(parameter) && track->curve.get().EvTangent(parameter, point, tangent);
        point = evaluated ? point : ON_3dPoint::UnsetPoint;
        tangent = evaluated ? tangent : ON_3dVector::ZeroVector;
    }
}

auto ruler_curve_of(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoRuler& ruler) -> std::unique_ptr<ON_Curve> {
    std::optional<Track> track = track_of(list, evaluation, part, list.rows.rails[ruler.rail]);
    if (!track) {
        return nullptr;
    }
    const auto fraction = [&track](double value) { return fraction_of(track->range, track->logarithmic, value); };
    const double from = evaluate(list, evaluation, part, ruler.drawn_from);
    const double to = evaluate(list, evaluation, part, ruler.drawn_to);
    const std::array<double, 2> ends = fraction(from) <= fraction(to) ? std::array{from, to} : std::array{to, from};
    const std::vector<double> parameters = parameters_of(*track, ends);
    const bool whole = track->closed && fraction(ends[1]) - fraction(ends[0]) >= 1.0 - ON_SQRT_EPSILON;
    std::unique_ptr<ON_Curve> curve = track->built ? std::move(track->built) : std::unique_ptr<ON_Curve>{track->curve.get().DuplicateCurve()};
    if (whole || !std::ranges::all_of(parameters, [](double parameter) { return std::isfinite(parameter); })) {
        return curve;
    }
    const bool wraps = track->closed && parameters[1] < parameters[0];
    const double length = curve->Domain().Length();
    if (wraps && !curve->ChangeClosedCurveSeam(parameters[0])) {
        return curve;
    }
    const ON_Interval kept = wraps ? ON_Interval{parameters[0], parameters[1] + length} : ON_Interval{parameters[0], parameters[1]};
    if (kept.IsIncreasing()) {
        static_cast<void>(curve->Trim(kept));
    }
    return curve;
}

auto marks_of(const List& list, Evaluation& evaluation, std::uint32_t primitive, const Look& look, const View& view, const CRhinoDisplayPipeline& pipeline) -> const Marks& {
    Marks& marks = evaluation.marks[primitive];
    const View placed = [&view, &model = pipeline.ModelTransform()] {
        View held = view;
        held.device = view.device * model;
        held.local = model.Inverse() * view.local;
        return held;
    }();
    if (list.rows.primitives[primitive].kind == RasmRhinoPrimitiveKindRuler) {
        rule(list, evaluation, primitive, pipeline, placed, marks);
    }
    dash_strokes(list, evaluation, primitive, look, placed, pipeline, marks);
    return marks;
}

}
