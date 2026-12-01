#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <format>
#include <functional>
#include <initializer_list>
#include <limits>
#include <memory>
#include <numbers>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <utility>
#include <vector>

#include "rhino/display/drawing.h"
#include "rhino/display/drawing.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"

namespace rasm::rhino::display {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t cull_chords = 64U;
constexpr double chord_angle = std::numbers::pi / 90.0;
constexpr double chord_tolerance = 0.25;
constexpr double label_clearance = 16.0;
constexpr double rank_emergence = 0.5;
constexpr double turn_limit = 0.5;

// --- [MODELS] --------------------------------------------------------------------------

struct Track {
    std::unique_ptr<ON_Curve> built;
    std::reference_wrapper<const ON_Curve> curve;
    ON_Interval range;
    double start;
    bool by_length;
    bool logarithmic;
    bool closed;
};

struct Across {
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
    bool fixed;
};

struct Measured {
    Line line;
    ON_2dPoint min;
    ON_2dPoint max;
};

struct Rank {
    std::reference_wrapper<const RasmRhinoGraduation> graduation;
    std::vector<double> values;
    std::vector<double> parameters;
    std::vector<ON_2dPoint> screen;
    std::vector<Run> runs;
    double spacing;
};

struct Ruling {
    const List& list;
    const Track& track;
    const View& view;
    const RasmRhinoRuler& ruler;
    const ON_Font& font;
    std::optional<const CRhinoDoc&> document;
    std::optional<ON_Plane> plane;
    ON_Interval drawn;
    ON_Interval visible;
    double height;
    double tracking;
    double gap;
    double spacing;
    double length;
    double cap;
    double dpi;
    RasmRhinoStyleFlags flags;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NUMBERS]

auto direction_of(ON_3dVector vector) -> ON_3dVector { return vector.Unitize() ? vector : ON_3dVector::ZeroVector; }

auto decimal(double base) {
    return [base](int places) { return std::pow(base, -places); };
}

auto sexagesimal(int places) -> double { return places <= 0 ? 1.0 : places == 1 ? 1.0 / 60.0 : 1.0 / (3600.0 * std::pow(10.0, places - 2)); }

auto places_of(double value, int deepest, std::invocable<int> auto place) -> int {
    const auto rounded = [value, &place](int places) { return std::round(value / place(places)) * place(places); };
    const double exact = rounded(deepest);
    const double tolerance = std::max(0.5 * place(deepest), ON_SQRT_EPSILON * std::fabs(value));
    const auto places = std::views::iota(0, std::max(deepest, 0) + 1);
    const auto found = std::ranges::find_if(places, [&](int held) { return std::fabs(rounded(held) - exact) <= tolerance; });
    return found == places.end() ? std::max(deepest, 0) : *found;
}

auto arc_digits_of(ON_DimStyle::angle_format display, double step) -> int {
    switch (display) {
    case ON_DimStyle::angle_format::DecimalDegrees:
        return places_of(step * ON_RADIANS_TO_DEGREES, 6, decimal(10.0));
    case ON_DimStyle::angle_format::DegMinSec:
        return places_of(step * ON_RADIANS_TO_DEGREES, 6, sexagesimal);
    case ON_DimStyle::angle_format::Radians:
        return places_of(step, 6, decimal(10.0));
    case ON_DimStyle::angle_format::Grads:
        return places_of(step * 200.0 / ON_PI, 6, decimal(10.0));
    }
    __builtin_verbose_trap("rasm-rhino", "an enumeration value past its cases reached a display list switch");
}

auto digits_of(const RasmRhinoFormat& shown, double step, std::optional<const CRhinoDoc&> document) -> int {
    switch (shown.kind) {
    case RasmRhinoFormatKindLength: {
        const ON::OBSOLETE_DistanceDisplayMode display = (document ? document->Properties().ModelUnitsAndTolerances() : ON_3dmUnitsAndTolerances::Millimeters).DistanceDisplayMode();
        return places_of(step, 7, decimal(shown.dimension <= 1 && display != ON::OBSOLETE_DistanceDisplayMode::Decimal ? 2.0 : 10.0));
    }
    case RasmRhinoFormatKindAngle:
        return arc_digits_of(ON_DimStyle::AngleFormatFromUnsigned(shown.angle), step);
    case RasmRhinoFormatKindNumber:
        return places_of(step * shown.factor, 7, decimal(10.0));
    case RasmRhinoFormatKindSplit:
        return places_of(step, 7, decimal(10.0));
    case RasmRhinoFormatKindItem:
        return shown.digits;
    }
    __builtin_verbose_trap("rasm-rhino", "an enumeration value past its cases reached a display list switch");
}

// --- [TRACKS]

auto track_of(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoRail& rail) -> std::optional<Track> {
    std::unique_ptr<ON_Curve> built = rail.places.count != 0U ? curve_of(list, evaluation, part, rail.places, rail.degree, 0U, Source::Current) : nullptr;
    const ON_Curve* const curve = rail.places.count != 0U ? built.get() : ON_Curve::Cast(list.rows.geometries[rail.geometry].get());
    if (curve == nullptr) {
        return std::nullopt;
    }
    const double from = evaluate(list, evaluation, part, rail.from);
    const double to = evaluate(list, evaluation, part, rail.to);
    const bool logarithmic = has_flag(rail.flags, RasmRhinoRailFlagBitsLogarithmic);
    return Track{
        .built = std::move(built),
        .curve = *curve,
        .range = ON_Interval{from, to},
        .start = from,
        .by_length = has_flag(rail.flags, RasmRhinoRailFlagBitsByLength),
        .logarithmic = logarithmic,
        .closed = curve->IsClosed(),
    };
}

auto normalized_of(const Track& track, double value) -> double {
    const double raw = fraction_of(track.range, track.logarithmic, value);
    return !ON_IsValid(raw) ? ON_DBL_QNAN : track.closed ? raw - std::floor(raw) : std::clamp(raw, 0.0, 1.0);
}

auto within_turn(const Track& track, double first, double value) -> bool {
    return !track.closed || std::fabs(fraction_of(track.range, track.logarithmic, value) - fraction_of(track.range, track.logarithmic, first)) < 1.0 - ON_SQRT_EPSILON;
}

auto parameters_of(const Track& track, std::span<const double> values) -> std::vector<double> {
    const ON_Curve& curve = track.curve.get();
    const ON_Interval domain = curve.Domain();
    const std::vector<double> normalized = values | std::views::transform([&track](double value) { return normalized_of(track, value); }) | std::ranges::to<std::vector>();
    if (!track.by_length) {
        return normalized | std::views::transform([&domain](double fraction) { return std::isfinite(fraction) ? domain.ParameterAt(fraction) : ON_DBL_QNAN; }) | std::ranges::to<std::vector>();
    }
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
    const ON_Curve& curve = track.curve.get();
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
    return screen_of(view, point).transform([](const ON_3dPoint& screen) { return ON_2dPoint{screen.x, screen.y}; }).value_or(ON_2dPoint::UnsetPoint);
}

auto local_of(const View& view, const ON_3dPoint& screen) -> ON_3dPoint { return view.local * screen; }

auto pixel_of(const View& view, const ON_3dPoint& point, const ON_3dPoint& screen) -> double { return local_of(view, ON_3dPoint{screen.x + 1.0, screen.y, screen.z}).DistanceTo(point); }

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

auto kept_of(std::span<const double> start, std::span<const double> end) -> std::optional<ON_Interval> {
    const auto [low, high] = std::ranges::fold_left(std::views::zip(start, end), std::array{0.0, 1.0}, [](const std::array<double, 2>& kept, const auto& sides) {
        const auto [from, to] = sides;
        const double crossing = from / (from - to);
        return std::array{from < 0.0 ? std::max(kept[0], crossing) : kept[0], to < 0.0 ? std::min(kept[1], crossing) : kept[1]};
    });
    return low < high ? std::optional{ON_Interval{low, high}} : std::nullopt;
}

auto append_stroke(const View& view, std::span<const ON_3dPoint> polyline, double on, double off, double phase, std::vector<ON_Line>& lines) -> void {
    const double period = on + off;
    for (const auto [from, to] : polyline | std::views::pairwise) {
        const std::array<double, 5> start = sides_of(view, from);
        const std::array<double, 5> end = sides_of(view, to);
        const std::optional<ON_Interval> ahead = kept_of(std::span{start}.first<1>(), std::span{end}.first<1>());
        const std::optional<ON_Interval> shown = kept_of(start, end);
        const auto at = [&](double along) { return screen_of(view, from + ((to - from) * along)).value_or(ON_3dPoint::UnsetPoint); };
        const auto apart = [](const ON_3dPoint& here, const ON_3dPoint& there) { return std::hypot(there.x - here.x, there.y - here.y); };
        if (shown && ahead) {
            const ON_3dPoint enter = at(shown->Min());
            const ON_3dVector across = at(shown->Max()) - enter;
            const double length = std::hypot(across.x, across.y);
            const double offset = std::fmod(phase + apart(at(ahead->Min()), enter), period);
            lines.append_range(std::views::indices(static_cast<std::size_t>(std::ceil((length + offset) / period))) | std::views::transform([&](std::size_t dash) {
                                   const double begin = (static_cast<double>(dash) * period) - offset;
                                   return std::array{std::max(begin, 0.0), std::min(begin + on, length)};
                               })
                               | std::views::filter([](const std::array<double, 2>& inked) { return inked[0] < inked[1]; }) | std::views::transform([&](const std::array<double, 2>& inked) {
                                     return ON_Line{local_of(view, enter + (across * (inked[0] / length))), local_of(view, enter + (across * (inked[1] / length)))};
                                 }));
        }
        phase += ahead ? apart(at(ahead->Min()), at(ahead->Max())) : 0.0;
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
    if (std::isfinite(pixel) && RhinoConvertCurveToPolyline(curve, 0, 0, chord_angle, 0.0, 0.0, chord_tolerance * pixel, 0.0, 0.0, polyline, true, &drawn)) {
        const std::size_t skipped = static_cast<std::size_t>(std::lround(seen->Min() * static_cast<double>(cull_chords)));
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
    sha1.AccumulateUnsigned64(evaluation.built[primitive].digest);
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

auto inside(const ON_4iRect& port, const ON_2dPoint& point) noexcept [[clang::nonallocating]] -> bool {
    return point.x >= port.left && point.x <= port.right && point.y >= port.top && point.y <= port.bottom;
}

auto distance(const ON_2dPoint& from, const ON_2dPoint& to) noexcept [[clang::nonallocating]] -> double { return std::sqrt(((to.x - from.x) * (to.x - from.x)) + ((to.y - from.y) * (to.y - from.y))); }

auto fits(std::span<const ON_2dPoint> screen, const ON_4iRect& port, double spacing) noexcept [[clang::nonallocating]] -> bool {
    return std::ranges::all_of(screen | std::views::pairwise, [&port, spacing](const auto& pair) noexcept {
        const auto& [from, to] = pair;
        return !inside(port, from) || !inside(port, to) || distance(from, to) >= spacing;
    });
}

auto fade_of(std::span<const ON_2dPoint> screen, std::size_t index, const ON_4iRect& port, double spacing) noexcept [[clang::nonallocating]] -> double {
    const auto room = [&](std::size_t neighbor) noexcept { return neighbor < screen.size() && inside(port, screen[neighbor]) ? distance(screen[index], screen[neighbor]) : spacing; };
    return std::clamp(((std::min(index == 0U ? spacing : room(index - 1U), room(index + 1U)) / spacing) - rank_emergence) / (1.0 - rank_emergence), 0.0, 1.0);
}

auto crowded(std::span<const ON_2dPoint> screen, std::size_t index, double length) noexcept [[clang::nonallocating]] -> bool {
    const auto close = [&](std::size_t neighbor) noexcept { return neighbor < screen.size() && distance(screen[index], screen[neighbor]) < length; };
    return (index > 0U && close(index - 1U)) || close(index + 1U);
}

auto rank_of(const Ruling& ruling, const RasmRhinoGraduation& graduation, std::span<const double> marked) -> std::optional<Rank> {
    const bool regular = graduation.marks.count == 0U;
    const double step = graduation.step;
    const double first = regular ? std::ceil((ruling.visible.Min() / step) - ON_SQRT_EPSILON) : 0.0;
    const double count = regular ? std::floor((ruling.visible.Max() / step) + ON_SQRT_EPSILON) - first + 1.0
                                 : static_cast<double>(std::ranges::count_if(marked, [&ruling](double mark) { return ruling.visible.Includes(mark); }));
    if (!(count <= ruling.cap)) {
        return std::nullopt;
    }
    std::vector<std::array<double, 2>> majors =
        regular ? std::views::indices(static_cast<std::size_t>(std::max(count, 0.0))) | std::views::transform([&](std::size_t index) {
                      const double value = (first + static_cast<double>(index)) * step;
                      return std::array{value, std::round((value - ruling.track.start) / step)};
                  }) | std::ranges::to<std::vector>()
                : std::views::zip(std::views::indices(marked.size()), marked) | std::views::filter([&ruling](const auto& mark) { return ruling.visible.Includes(std::get<1>(mark)); })
                      | std::views::transform([](const auto& mark) { return std::array{std::get<1>(mark), static_cast<double>(std::get<0>(mark))}; }) | std::ranges::to<std::vector>();
    std::ranges::sort(majors, {}, [](const std::array<double, 2>& major) { return major[0]; });
    const double opening = majors.empty() ? 0.0 : majors.front()[0];
    std::erase_if(majors, [&](const std::array<double, 2>& major) { return !within_turn(ruling.track, opening, major[0]); });
    std::vector<double> values = majors | std::views::transform([](const std::array<double, 2>& major) { return major[0]; }) | std::ranges::to<std::vector>();
    std::vector<double> parameters = parameters_of(ruling.track, values);
    std::vector<ON_2dPoint> screen =
        points_at(ruling.track, parameters) | std::views::transform([&ruling](const ON_3dPoint& point) { return flat_of(ruling.view, point); }) | std::ranges::to<std::vector>();
    const auto label = [&](const std::array<double, 2>& major) {
        return measure(tick_label_of(ruling.list, graduation, major[0], major[1], ruling.document), ruling.font, ruling.height, ruling.tracking, ruling.flags);
    };
    std::vector<Run> runs = has_flag(ruling.ruler.flags, RasmRhinoRulerFlagBitsLabels) ? majors | std::views::transform(label) | std::ranges::to<std::vector>() : std::vector<Run>{};
    const double spacing =
        runs.empty() ? ruling.spacing
                     : std::max(ruling.spacing, std::ranges::fold_left(runs, 0.0, [](double held, const Run& run) { return std::max(held, run.max.x - run.min.x); }) + (label_clearance * ruling.dpi));
    return Rank{.graduation = graduation, .values = std::move(values), .parameters = std::move(parameters), .screen = std::move(screen), .runs = std::move(runs), .spacing = spacing};
}

// --- [TICKS]

auto facing_of(const Ruling& ruling, double parameter, const ON_3dVector& tangent) -> ON_3dVector {
    return ruling.plane                                                      ? direction_of(ON_CrossProduct(ruling.plane->zaxis, tangent))
           : has_flag(ruling.ruler.flags, RasmRhinoRulerFlagBitsFacesNormal) ? [&] {
                 ON_Plane frame;
                 return ruling.track.curve.get().FrameAt(parameter, frame) ? direction_of(frame.yaxis) : ON_3dVector::ZeroVector;
             }()
                                                                             : ON_3dVector::ZeroVector;
}

auto across_of(const Ruling& ruling, double parameter) -> std::optional<Across> {
    ON_3dPoint point;
    ON_3dVector tangent;
    if (!std::isfinite(parameter) || !ruling.track.curve.get().EvTangent(parameter, point, tangent)) {
        return std::nullopt;
    }
    return screen_of(ruling.view, point).and_then([&](const ON_3dPoint& screen) {
        const double pixel = pixel_of(ruling.view, point, screen);
        return screen_of(ruling.view, point + (tangent * pixel)).transform([&](const ON_3dPoint& ahead) {
            const ON_2dVector step{ahead.x - screen.x, ahead.y - screen.y};
            const double foreshortening = step.Length();
            const ON_2dVector along = foreshortening > ON_ZERO_TOLERANCE ? step / foreshortening : ON_2dVector{1.0, 0.0};
            return Across{
                .point = point,
                .screen = screen,
                .facing = facing_of(ruling, parameter, tangent),
                .along = along,
                .left = ON_2dVector{along.y, -along.x},
                .pixel = pixel,
                .foreshortening = foreshortening,
            };
        });
    });
}

auto reach_of(const Ruling& ruling, const Across& across, double side, double length) -> ON_3dPoint {
    return across.facing.IsZero() ? local_of(ruling.view, ON_3dPoint{across.screen.x + (side * length * across.left.x), across.screen.y + (side * length * across.left.y), across.screen.z})
                                  : across.point + (across.facing * (side * length * across.pixel));
}

auto normal_of(const Ruling& ruling, const Across& across, double side) -> ON_2dVector {
    const ON_2dVector flat = across.left * side;
    return across.facing.IsZero() ? flat
                                  : screen_of(ruling.view, across.point + (across.facing * (side * across.pixel)))
                                        .and_then([&across](const ON_3dPoint& ahead) {
                                            ON_2dVector toward{ahead.x - across.screen.x, ahead.y - across.screen.y};
                                            return toward.Unitize() ? std::optional{toward} : std::nullopt;
                                        })
                                        .value_or(flat);
}

auto mark_of(const Run& run, std::uint32_t index, double fade, const Across& across, const ON_2dVector& normal, double clearance, bool turns) -> Mark {
    const bool turned = turns && across.foreshortening >= turn_limit;
    const double heading = std::atan2(-across.along.y, across.along.x);
    const double angle = !turned ? 0.0 : heading > std::numbers::pi / 2.0 ? heading - std::numbers::pi : heading < -std::numbers::pi / 2.0 ? heading + std::numbers::pi : heading;
    const double width = run.max.x - run.min.x;
    const double height = run.max.y - run.min.y;
    const double extent = turned ? 0.5 * height : 0.5 * ((width * std::fabs(normal.x)) + (height * std::fabs(normal.y)));
    ON_2dVector middle{0.5 * (run.min.x + run.max.x), -0.5 * (run.min.y + run.max.y)};
    middle.Rotate(-angle);
    const double offset = clearance + extent;
    return Mark{.at = ON_2dPoint{across.screen.x + (normal.x * offset) - middle.x, across.screen.y + (normal.y * offset) - middle.y}, .angle = angle, .fade = fade, .run = index};
}

auto ticks_of(const Ruling& ruling, const Rank& rank) -> std::vector<Tick> {
    const RasmRhinoGraduation& graduation = rank.graduation.get();
    const double step = graduation.step;
    const double major = static_cast<double>(ruling.ruler.major) * ruling.dpi;
    const double divisions = static_cast<double>(graduation.divisions);
    const double first = std::floor(ruling.visible.Min() / step);
    const std::vector<std::array<double, 2>> intervals =
        graduation.marks.count == 0U
            ? std::views::indices(static_cast<std::size_t>(std::floor(ruling.visible.Max() / step) - first + 1.0))
                  | std::views::transform([first, step](std::size_t multiple) { return std::array{(first + static_cast<double>(multiple)) * step, step}; }) | std::ranges::to<std::vector>()
            : rank.values | std::views::pairwise | std::views::transform([](const auto& pair) { return std::array{std::get<0>(pair), std::get<1>(pair) - std::get<0>(pair)}; })
                  | std::ranges::to<std::vector>();
    const double shortest = std::max(static_cast<double>(std::min(ruling.ruler.medium, ruling.ruler.minor)), 1.0) * ruling.dpi;
    const bool room = static_cast<double>(intervals.size()) * std::max(divisions - 1.0, 0.0) * shortest <= ruling.length;
    std::vector<Tick> ticks = rank.values | std::views::transform([major](double value) { return Tick{.value = value, .length = major, .fixed = true}; }) | std::ranges::to<std::vector>();
    ticks.append_range(std::array{ruling.drawn.Min(), ruling.drawn.Max()} | std::views::filter([&rank, &ruling](double end) {
                           return ruling.visible.Includes(end) && std::ranges::none_of(rank.values, [end](double value) { return equal(value, end); });
                       })
                       | std::views::transform([major](double end) { return Tick{.value = end, .length = major, .fixed = true}; }));
    const std::vector<Tick> divided =
        !room ? std::vector<Tick>{}
              : intervals | std::views::transform([&](const std::array<double, 2>& interval) {
                    return std::views::iota(1U, std::max(graduation.divisions, 1U)) | std::views::transform([&ruling, &graduation, divisions, interval](std::uint32_t part) {
                               const bool medium = 2U * part == graduation.divisions;
                               return Tick{
                                   .value = interval[0] + (interval[1] * static_cast<double>(part) / divisions),
                                   .length = static_cast<double>(medium ? ruling.ruler.medium : ruling.ruler.minor) * ruling.dpi,
                                   .fixed = false,
                               };
                           });
                }) | std::views::join
                    | std::views::filter(
                        [&](const Tick& tick) { return ruling.visible.Includes(tick.value) && std::ranges::none_of(ticks, [&tick](const Tick& held) { return equal(held.value, tick.value); }); })
                    | std::ranges::to<std::vector>();
    ticks.append_range(divided);
    std::ranges::sort(ticks, {}, &Tick::value);
    const double opening = ticks.empty() ? 0.0 : ticks.front().value;
    std::erase_if(ticks, [&](const Tick& tick) { return !within_turn(ruling.track, opening, tick.value); });
    return ticks;
}

auto rule_ticks(const Ruling& ruling, const Rank& rank, Marks& marks) -> void {
    const std::vector<Tick> ticks = ticks_of(ruling, rank);
    const std::vector<double> values = ticks | std::views::transform(&Tick::value) | std::ranges::to<std::vector>();
    const std::vector<std::optional<Across>> crossings =
        parameters_of(ruling.track, values) | std::views::transform([&ruling](double parameter) { return across_of(ruling, parameter); }) | std::ranges::to<std::vector>();
    const std::vector<ON_2dPoint> screen = crossings | std::views::transform([](const std::optional<Across>& across) {
                                               return across.transform([](const Across& held) { return ON_2dPoint{held.screen.x, held.screen.y}; }).value_or(ON_2dPoint::UnsetPoint);
                                           })
                                           | std::ranges::to<std::vector>();
    const std::array<std::optional<double>, 2> sides{has_flag(ruling.ruler.flags, RasmRhinoRulerFlagBitsLeft) ? std::optional{1.0} : std::nullopt,
                                                     has_flag(ruling.ruler.flags, RasmRhinoRulerFlagBitsRight) ? std::optional{-1.0} : std::nullopt};
    for (const auto [index, tick, across] : std::views::zip(std::views::indices(ticks.size()), ticks, crossings)) {
        if (!across || (!tick.fixed && crowded(screen, index, tick.length))) {
            continue;
        }
        for (const std::optional<double>& side : sides) {
            if (side) {
                marks.lines.emplace_back(across->point, reach_of(ruling, *across, *side, tick.length));
            }
        }
        marks.values.push_back(tick.value);
    }
}

auto rule_labels(const Ruling& ruling, const Rank& rank, bool emerging, std::span<const double> covered, Marks& marks) -> void {
    const bool left = has_flag(ruling.ruler.flags, RasmRhinoRulerFlagBitsLeft);
    const bool right = has_flag(ruling.ruler.flags, RasmRhinoRulerFlagBitsRight);
    const double side = right && !left ? 1.0 : -1.0;
    const bool ticked = side < 0.0 ? right : left;
    const double major = static_cast<double>(ruling.ruler.major) * ruling.dpi;
    const bool turns = has_flag(ruling.ruler.flags, RasmRhinoRulerFlagBitsTurned);
    for (const auto [index, value, parameter, run] : std::views::zip(std::views::indices(rank.values.size()), rank.values, rank.parameters, rank.runs)) {
        const double fade = emerging ? fade_of(rank.screen, index, ruling.view.port, rank.spacing) : 1.0;
        const bool shown = fade > 0.0 && inside(ruling.view.port, rank.screen[index]) && std::ranges::none_of(covered, [value](double held) { return equal(held, value); });
        if (const std::optional<Across> across = shown ? across_of(ruling, parameter) : std::nullopt) {
            const double tick = ticked ? screen_of(ruling.view, reach_of(ruling, *across, side, major))
                                             .transform([&across](const ON_3dPoint& end) { return std::hypot(end.x - across->screen.x, end.y - across->screen.y); })
                                             .value_or(0.0)
                                       : 0.0;
            marks.labels.push_back(mark_of(run, static_cast<std::uint32_t>(marks.runs.size()), fade, *across, normal_of(ruling, *across, side), tick + ruling.gap, turns));
            marks.runs.push_back(run);
        }
    }
}

auto rule(const List& list, Evaluation& evaluation, std::uint32_t primitive, const CRhinoDisplayPipeline& pipeline, const View& view, Marks& marks) -> void {
    const RasmRhinoRuler& ruler = list.rows.primitives[primitive].data.ruler;
    const RasmRhinoRail& rail = list.rows.rails[ruler.rail];
    const std::uint32_t part = list.rows.owners[primitive];
    const auto value = [&](const RasmRhinoScalar& scalar) { return evaluate(list, evaluation, part, scalar); };
    const auto scalars = [&list](RasmRhinoRange range) { return slice(list.rows.scalars, range); };
    const std::span<const RasmRhinoGraduation> graduations = slice(list.rows.graduations, ruler.graduations);
    const auto marks_in = [&scalars](const RasmRhinoGraduation& graduation) { return scalars(graduation.marks); };
    const RasmRhinoStyle& lettering = style_of(list, evaluation, ruler.label_style);
    const double drawn_from = value(ruler.drawn_from);
    const double drawn_to = value(ruler.drawn_to);
    const std::array<double, 5> read{
        value(rail.from), value(rail.to), drawn_from, drawn_to, value(std::span{lettering.states}[static_cast<std::size_t>(evaluation.placements[part].state)].font_size) * evaluation.dpi};
    const CRhinoDoc* const source = pipeline.GeometrySource();
    ON_SHA1 sha1;
    sha1.AccumulateUnsigned64(list.defined);
    accumulate(sha1, evaluation, view);
    sha1.AccumulateDoubleArray(read.size(), read.data());
    for (const RasmRhinoScalar& scalar : scalars(rail.places)) {
        sha1.AccumulateDouble(value(scalar));
    }
    for (const RasmRhinoScalar& scalar : graduations | std::views::transform(marks_in) | std::views::join) {
        sha1.AccumulateDouble(value(scalar));
    }
    sha1.AccumulateUnsigned32(source == nullptr ? 0U : source->RuntimeSerialNumber());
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
    const std::size_t lead = static_cast<std::size_t>(std::lround(seen->Min() * static_cast<double>(cull_chords)));
    const std::size_t tail = static_cast<std::size_t>(std::lround(seen->Max() * static_cast<double>(cull_chords)));
    const double spacing = static_cast<double>(ruler.spacing) * evaluation.dpi;
    const double length = projected_length(view, std::span{chords}.subspan(lead, tail - lead + 1U));
    const Ruling ruling{
        .list = list,
        .track = *track,
        .view = view,
        .ruler = ruler,
        .font = list.rows.fonts[lettering.font].get(),
        .document = source == nullptr ? std::nullopt : std::optional<const CRhinoDoc&>{*source},
        .plane = has_flag(ruler.flags, RasmRhinoRulerFlagBitsFacesPlane) ? std::optional{frame_of(ruler.plane)} : std::nullopt,
        .drawn = drawn,
        .visible = ON_Interval{drawn.ParameterAt(seen->Min()), drawn.ParameterAt(seen->Max())},
        .height = read[4],
        .tracking = static_cast<double>(lettering.tracking) * evaluation.dpi,
        .gap = static_cast<double>(lettering.gap) * evaluation.dpi,
        .spacing = spacing,
        .length = length,
        .cap = (length / spacing) + 2.0,
        .dpi = evaluation.dpi,
        .flags = lettering.flags,
    };
    const std::vector<std::vector<double>> marked =
        graduations | std::views::transform([&](const RasmRhinoGraduation& graduation) { return marks_in(graduation) | std::views::transform(value) | std::ranges::to<std::vector>(); })
        | std::ranges::to<std::vector>();
    std::optional<Rank> chosen;
    std::optional<Rank> finer;
    for (const auto [graduation, values] : std::views::zip(graduations, marked)) {
        std::optional<Rank> rank = rank_of(ruling, graduation, values);
        if (rank && fits(rank->screen, view.port, rank->spacing)) {
            chosen = std::move(rank);
            break;
        }
        if (rank) {
            finer = std::move(rank);
        }
    }
    if (const std::optional<Rank>& ticked = chosen ? chosen : finer) {
        rule_ticks(ruling, *ticked, marks);
    }
    if (chosen && has_flag(ruler.flags, RasmRhinoRulerFlagBitsLabels)) {
        rule_labels(ruling, *chosen, false, {}, marks);
        if (finer) {
            rule_labels(ruling, *finer, true, chosen->values, marks);
        }
    }
}

// --- [TEXT]

auto number_of(double value, int digits, std::optional<const CRhinoDoc&> document) -> ON_wString {
    ON_wString text;
    if (digits < 0) {
        RhinoFormatNumber(value, text);
        return text;
    }
    const wchar_t separator = document ? document->m_dimstyle_table.CurrentDimStyle().DecimalSeparator() : ON_DimStyle::Default.DecimalSeparator();
    ON_TextContent::FormatLength(value, ON_DimStyle::LengthDisplay::ModelUnits, 0.0, digits, ON_DimStyle::suppress_zero::None, false, separator, text);
    return text;
}

auto length_of(const RasmRhinoFormat& shown, double value, std::optional<const CRhinoDoc&> document) -> ON_wString {
    if (!document) {
        return number_of(value, shown.digits, std::nullopt);
    }
    ON_3dmUnitsAndTolerances units = document->Properties().ModelUnitsAndTolerances();
    if (shown.digits >= 0) {
        units.SetDistanceDisplayPrecision(shown.digits);
    }
    if (shown.dimension > 1) {
        ON_wString text = number_of(value, units.DistanceDisplayPrecision(), document);
        text += static_cast<wchar_t>(ON_UnicodeCodePoint::ON_Space);
        text += RhinoLocalizedUnitSystemName(false, false, true, units.m_unit_system);
        text += static_cast<wchar_t>(shown.dimension == 2 ? ON_UnicodeCodePoint::ON_Superscript2 : ON_UnicodeCodePoint::ON_Superscript3);
        return text;
    }
    ON_wString text;
    RhinoFormatNumber(value, units, text, true);
    return text;
}

auto angle_of(const RasmRhinoFormat& shown, double value, std::optional<const CRhinoDoc&> document) -> ON_wString {
    ON_DimStyle style{document ? static_cast<const ON_DimStyle&>(document->m_dimstyle_table.CurrentDimStyle()) : ON_DimStyle::Default};
    const ON_DimStyle::angle_format display = ON_DimStyle::AngleFormatFromUnsigned(shown.angle);
    const int resolution = shown.digits >= 0 ? shown.digits : style.AngleResolution();
    style.SetAngleFormat(display);
    style.SetAngleResolution(display == ON_DimStyle::angle_format::DegMinSec ? places_of(value * ON_RADIANS_TO_DEGREES, resolution, sexagesimal) : resolution);
    ON_wString text;
    ON_TextContent::FormatAngleMeasurement(value, &style, nullptr, text);
    return text;
}

auto split_of(const List& list, const RasmRhinoFormat& shown, double value) -> ON_wString {
    const std::span<const RasmRhinoPiece> pieces = slice(list.rows.pieces, shown.pieces);
    const int places = std::max(shown.digits, 0);
    const double scale = std::pow(10.0, places);
    const double whole = std::round(std::fabs(value) * scale) / scale;
    std::vector<double> parts(pieces.size());
    double leading = whole;
    for (const std::size_t index : std::views::indices(pieces.size()) | std::views::reverse) {
        parts[index] = std::fmod(leading, pieces[index].radix);
        leading = std::floor(leading / pieces[index].radix);
    }
    ON_wString text;
    if (value < 0.0 && whole > 0.0) {
        text += static_cast<wchar_t>(ON_UnicodeCodePoint::ON_HyphenMinus);
    }
    text += std::format(L"{:.{}f}", leading, pieces.empty() ? places : 0).c_str();
    for (const auto [index, piece, part] : std::views::zip(std::views::indices(pieces.size()), pieces, parts)) {
        const int decimals = index + 1U == pieces.size() ? places : 0;
        text += text_of(list.rows, piece.separator);
        text += std::format(L"{:0{}.{}f}", part, std::max(piece.padding, 0) + (decimals > 0 ? decimals + 1 : 0), decimals).c_str();
    }
    return text;
}

auto item_of(const List& list, const RasmRhinoFormat& shown, double value) -> ON_wString {
    const std::span<const RasmRhinoRange> items = slice(list.rows.texts, shown.items);
    const double index = std::round(value);
    return index >= 0.0 && index < static_cast<double>(items.size()) ? text_of(list.rows, items[static_cast<std::size_t>(index)]) : text_of(list.rows, shown.unset);
}

auto displacement_of(const List& list, std::optional<const CRhinoDoc&> document) -> ON_wString {
    const std::optional<std::uint32_t> pressed = list.interaction.pressed.transform([](const Press& press) { return press.part; });
    if (!pressed || list.rows.parts[*pressed].input.kind != RasmRhinoInputKindHold) {
        return ON_wString{};
    }
    const RasmRhinoDrag& drag = list.rows.drags[list.rows.parts[*pressed].input.drag];
    std::vector<std::uint32_t> held =
        slice(list.rows.motions, drag.motions)
        | std::views::transform([](const RasmRhinoMotion& motion) { return std::views::iota(motion.components.first, motion.components.first + motion.components.count); }) | std::views::join
        | std::ranges::to<std::vector>();
    std::ranges::sort(held);
    const auto [repeated, tail] = std::ranges::unique(held);
    held.erase(repeated, tail);
    const auto moved = [&list](std::uint32_t component) { return list.values[component].current - list.values[component].initial; };
    const std::vector<std::uint32_t> changed =
        held | std::views::filter([&list](std::uint32_t component) { return !equal(list.values[component].current, list.values[component].initial); }) | std::ranges::to<std::vector>();
    const std::span<const std::uint32_t> listed = changed.empty() ? std::span<const std::uint32_t>{held}.first(std::min<std::size_t>(held.size(), 1U)) : std::span<const std::uint32_t>{changed};
    ON_wString text;
    for (const auto [index, component] : std::views::zip(std::views::indices(listed.size()), listed)) {
        text += index == 0U ? L"Δ " : L", ";
        text += moved(component) > 0.0 ? L"+" : L"";
        text += format(list, list.rows.formats[list.rows.components[component].format], moved(component), document);
    }
    return text;
}

auto measured_of(ON_wString text, const ON_Font& font, double scale, double spacing, double baseline) -> Measured {
    ON_TextBox box;
    ON_TextBox listed;
    ON_SimpleArray<const ON_FontGlyph*> found;
    const bool laid = !text.IsEmpty() && ON_FontGlyph::GetGlyphListBoundingBox(text.Array(), &font, true, 1.0, box) > 0 && box.IsSet();
    const bool lined = laid && ON_FontGlyph::GetGlyphList(text.Array(), &font, ON_UnicodeCodePoint::ON_InvalidCodePoint, found, false, 1.0, listed) == 1;
    const std::span<const ON_FontGlyph* const> glyphs =
        lined ? elements_of(found.Array(), found.UnsignedCount()).value_or(std::span<const ON_FontGlyph* const>{}) : std::span<const ON_FontGlyph* const>{};
    const std::vector<int> numerals = std::views::iota(ON__UINT32{'0'}, ON__UINT32{'9'} + 1U) | std::views::transform([&font](ON__UINT32 point) { return font.CodePointGlyph(point); })
                                      | std::views::filter([](const ON_FontGlyph* glyph) { return glyph != nullptr; })
                                      | std::views::transform([](const ON_FontGlyph* glyph) { return glyph->GlyphBox().m_advance.i; }) | std::ranges::to<std::vector>();
    const int tabular = numerals.empty() ? 0 : std::ranges::max(numerals);
    const bool proportional = !numerals.empty() && std::ranges::min(numerals) != tabular;
    const auto numeral = [proportional](const ON_FontGlyph* glyph) { return proportional && glyph->CodePoint() >= ON__UINT32{'0'} && glyph->CodePoint() <= ON__UINT32{'9'}; };
    const bool placed = std::cmp_equal(glyphs.size(), text.Length()) && (std::fabs(spacing) > 0.0 || std::ranges::any_of(glyphs, numeral));
    const std::vector<double> cells =
        placed ? glyphs | std::views::transform([&](const ON_FontGlyph* glyph) { return scale * (numeral(glyph) ? tabular : glyph->GlyphBox().m_advance.i); }) | std::ranges::to<std::vector>()
               : std::vector<double>{};
    std::vector<double> starts(cells.size());
    std::exclusive_scan(cells.begin(), cells.end(), starts.begin(), 0.0);
    const double left = laid ? scale * box.m_bbmin.i : 0.0;
    const double right = placed ? starts.back() + cells.back() + (static_cast<double>(cells.size() - 1U) * spacing) : laid ? scale * box.m_bbmax.i : 0.0;
    return Measured{
        .line = Line{.text = std::move(text),
                     .positions = std::views::zip(std::views::indices(cells.size()), glyphs, starts) | std::views::transform([&](const auto& glyph) {
                                      const auto& [index, held, start] = glyph;
                                      return ON_2dPoint{start + (static_cast<double>(index) * spacing) + (numeral(held) ? 0.5 * scale * (tabular - held->GlyphBox().m_advance.i) : 0.0), 0.0};
                                  })
                                  | std::ranges::to<std::vector>(),
                     .origin = ON_2dVector{0.0, -baseline}},
        .min = ON_2dPoint{std::min(left, 0.0), (laid ? scale * box.m_bbmin.j : 0.0) - baseline},
        .max = ON_2dPoint{right, (laid ? scale * box.m_bbmax.j : 0.0) - baseline},
    };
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

auto drawn_of(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoRuler& ruler) -> std::unique_ptr<ON_Curve> {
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

auto marks_of(const List& list, Evaluation& evaluation, std::uint32_t primitive, const Look& look, CRhinoDisplayPipeline& pipeline) -> const Marks& {
    Marks& marks = evaluation.marks[primitive];
    if (const std::optional<View> view = view_of(pipeline)) {
        if (list.rows.primitives[primitive].kind == RasmRhinoPrimitiveKindRuler) {
            rule(list, evaluation, primitive, pipeline, *view, marks);
        }
        dash_strokes(list, evaluation, primitive, look, *view, pipeline, marks);
    }
    return marks;
}

auto format(const List& list, const RasmRhinoFormat& format, double value, std::optional<const CRhinoDoc&> document) -> ON_wString {
    if (!ON_IsValid(value)) {
        return text_of(list.rows, format.unset);
    }
    ON_wString text = [&] {
        switch (format.kind) {
        case RasmRhinoFormatKindLength:
            return length_of(format, value, document);
        case RasmRhinoFormatKindAngle:
            return angle_of(format, value, document);
        case RasmRhinoFormatKindNumber:
            return number_of(value * format.factor, format.digits, document);
        case RasmRhinoFormatKindSplit:
            return split_of(list, format, value);
        case RasmRhinoFormatKindItem:
            return item_of(list, format, value);
        }
        __builtin_verbose_trap("rasm-rhino", "an enumeration value past its cases reached a display list switch");
    }();
    text += text_of(list.rows, format.suffix);
    return text;
}

auto tick_label_of(const List& list, const RasmRhinoGraduation& graduation, double value, double index, std::optional<const CRhinoDoc&> document) -> ON_wString {
    const bool regular = graduation.marks.count == 0U;
    const RasmRhinoFormat& stated = list.rows.formats[graduation.format];
    RasmRhinoFormat shown = stated;
    shown.digits = stated.digits < 0 && regular ? digits_of(stated, graduation.step, document) : stated.digits;
    const double items = static_cast<double>(shown.items.count);
    const double item = regular && items > 0.0 ? std::fmod(std::fmod(index, items) + items, items) : index;
    return format(list, shown, shown.kind == RasmRhinoFormatKindItem ? item : value, document);
}

auto reading_of(const List& list, Evaluation& evaluation, std::uint32_t part, RasmRhinoRange readings, std::optional<const CRhinoDoc&> document) -> ON_wString {
    ON_wString text;
    for (const RasmRhinoReadingRun& run : slice(list.rows.readings, readings)) {
        text += [&]() -> ON_wString {
            switch (run.kind) {
            case RasmRhinoReadingKindText:
                return text_of(list.rows, run.text);
            case RasmRhinoReadingKindValue:
                return format(list, list.rows.formats[run.format], evaluate(list, evaluation, part, run.value), document);
            case RasmRhinoReadingKindDisplacement:
                return displacement_of(list, document);
            }
            __builtin_verbose_trap("rasm-rhino", "an enumeration value past its cases reached a display list switch");
        }();
    }
    return text;
}

auto measure(ON_wString text, const ON_Font& font, double height, double tracking, RasmRhinoStyleFlags flags) -> Run {
    const double scale = height / static_cast<double>(ON_Font::Constants::AnnotationFontCellHeight);
    const double leading = scale * static_cast<double>(font.FontMetrics().LineSpace());
    ON_wString cased = has_flag(flags, RasmRhinoStyleFlagBitsUpper) ? text.MapString(ON_Locale::CurrentCulture, ON_StringMapType::UpperCase) : std::move(text);
    for (const wchar_t* const breaking : {L"\r\n", L"\r", L"\u2028", L"\u2029"}) {
        static_cast<void>(cased.Replace(breaking, L"\n"));
    }
    const std::wstring_view whole{cased.Array(), static_cast<std::size_t>(cased.Length())};
    const std::vector<Measured> measured = std::views::zip(std::views::iota(0UZ), whole | std::views::split(L'\n')) | std::views::transform([&](const auto& row) {
                                               const auto& [index, line] = row;
                                               return measured_of(ON_wString{std::to_address(line.begin()), static_cast<int>(std::ranges::distance(line))},
                                                                  font,
                                                                  scale,
                                                                  tracking,
                                                                  static_cast<double>(index) * leading);
                                           })
                                           | std::ranges::to<std::vector>();
    const ON_BoundingBox box = std::ranges::fold_left(measured, ON_BoundingBox::EmptyBoundingBox, [](ON_BoundingBox held, const Measured& line) {
        static_cast<void>(held.Set(line.min, true));
        static_cast<void>(held.Set(line.max, true));
        return held;
    });
    return Run{
        .lines = measured | std::views::transform(&Measured::line) | std::ranges::to<std::vector>(),
        .font = font,
        .min = box.IsValid() ? ON_2dPoint{box.m_min} : ON_2dPoint::Origin,
        .max = box.IsValid() ? ON_2dPoint{box.m_max} : ON_2dPoint::Origin,
        .height = height,
    };
}

}
