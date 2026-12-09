#include <magic_enum/magic_enum_flags.hpp>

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
#include "rhino/runtime/interop.hpp"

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

struct Sight {
    ON_Interval range;
    double before;
    double length;
};

struct Ruler_frame {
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
    std::reference_wrapper<const rasm_rhino_graduation> graduation;
    std::vector<double> values;
    std::vector<double> parameters;
    std::vector<ON_2dPoint> screen;
    std::vector<Run> runs;
    double spacing;
};

struct Ruler_context {
    Reader reader;
    std::reference_wrapper<const Track> track;
    std::reference_wrapper<const View> view;
    std::reference_wrapper<const rasm_rhino_ruler> ruler;
    std::reference_wrapper<const rasm_rhino_style> lettering;
    ON_Interval drawn;
    ON_Interval visible;
    double height;
    double length;
    double dpi;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TRACKS]

auto track_of(const Reader& reader, const rasm_rhino_rail& rail) -> std::optional<Track> {
    std::unique_ptr<ON_Curve> built = rail.places.count != 0U ? curve_of(reader, rail.places, rail.degree, rasm_rhino_path_flags{}) : nullptr;
    const ON_Curve* const curve = rail.places.count != 0U ? built.get() : &cast<ON_Curve>(reader.rows().geometries[rail.geometry])->get();
    if (curve == nullptr) {
        return std::nullopt;
    }
    return Track{
        .built = std::move(built),
        .curve = *curve,
        .range = ON_Interval{evaluate(reader, rail.from), evaluate(reader, rail.to)},
        .by_length = magic_enum::enum_flags_test(rail.flags, rasm_rhino_rail_flags_by_length),
        .logarithmic = magic_enum::enum_flags_test(rail.flags, rasm_rhino_rail_flags_logarithmic),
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
        return values
               | std::views::transform(fraction)
               | std::views::transform([&domain](double at) { return std::isfinite(at) ? domain.ParameterAt(at) : ON_DBL_QNAN; })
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

auto stations_of(const ON_Interval& range) {
    return std::views::indices(cull_chords + 1U) | std::views::transform([range](std::size_t chord) { return range.ParameterAt(static_cast<double>(chord) / static_cast<double>(cull_chords)); });
}

auto points_at(const Track& track, std::span<const double> parameters) -> std::vector<ON_3dPoint> {
    const ON_Curve& curve = track.curve;
    return parameters | std::views::transform([&curve](double parameter) { return std::isfinite(parameter) ? curve.PointAt(parameter) : ON_3dPoint::UnsetPoint; }) | std::ranges::to<std::vector>();
}

// --- [VIEWS]

auto hash_of(const Reader& reader, const Primitive_cache& built, const View& view) -> ON_SHA1 {
    const auto port = std::bit_cast<std::array<int, 4>>(view.port);
    ON_SHA1 sha1;
    sha1.AccumulateSubHash(built.digest);
    sha1.AccumulateTransformation(view.device);
    sha1.AccumulateInteger32Array(port.size(), port.data());
    sha1.AccumulateDouble(reader.evaluation().dpi);
    return sha1;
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

auto view_in(const View& view, const ON_Xform& model) -> View {
    View held = view;
    held.device = view.device * model;
    held.local = model.Inverse() * view.local;
    return held;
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

auto sight_of(std::span<const ON_3dPoint> points, const View& view, const CRhinoDisplayPipeline& pipeline) -> std::optional<Sight> {
    const std::size_t chords = points.size() - 1U;
    const auto every = std::views::indices(chords);
    const auto fraction = [chords](std::size_t chord) { return static_cast<double>(chord) / static_cast<double>(chords); };
    const auto seen = [&](std::size_t chord) {
        const ON_Line line{points[chord], points[chord + 1U]};
        return line.from.IsValid() && line.to.IsValid() && pipeline.IsVisible(line.BoundingBox());
    };
    const auto first = std::ranges::find_if(every, seen);
    if (first == every.end()) {
        return std::nullopt;
    }
    const std::size_t from = *first - std::min<std::size_t>(*first, 1U);
    const std::size_t to = std::min(*std::ranges::find_if(every | std::views::reverse, seen) + 2U, chords);
    return Sight{
        .range = ON_Interval{fraction(from), fraction(to)},
        .before = projected_length(view, points.first(from + 1U)),
        .length = projected_length(view, points.subspan(from, to - from + 1U)),
    };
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
            lines.append_range(
                std::views::indices(static_cast<std::size_t>(std::ceil((length + offset) / period)))
                | std::views::transform([&](std::size_t dash) {
                      const double begin = (static_cast<double>(dash) * period) - offset;
                      return ON_Interval{std::max(begin, 0.0), std::min(begin + on, length)};
                  })
                | std::views::filter([](const ON_Interval& inked) { return inked.IsIncreasing(); })
                | std::views::transform([&](const ON_Interval& inked) { return ON_Line{view.local * crossing.PointAt(inked[0] / length), view.local * crossing.PointAt(inked[1] / length)}; }));
        }
        phase += ahead ? ON_2dPoint{at(ahead->Min())}.DistanceTo(at(ahead->Max())) : 0.0;
    }
}

auto dash(const View& view, const CRhinoDisplayPipeline& pipeline, const ON_Curve& curve, double on, double off, std::vector<ON_Line>& lines) -> void {
    const ON_Interval domain = curve.Domain();
    const std::optional<Sight> seen =
        sight_of(stations_of(domain) | std::views::transform([&curve](double parameter) { return curve.PointAt(parameter); }) | std::ranges::to<std::vector>(), view, pipeline);
    if (!seen) {
        return;
    }
    ON_Interval drawn = domain.ParameterAt(seen->range);
    const double pixel =
        std::ranges::min(std::array{0.0, 0.5, 1.0} | std::views::transform([&](double fraction) {
                             const ON_3dPoint point = curve.PointAt(drawn.ParameterAt(fraction));
                             return screen_of(view, point).transform([&](const ON_3dPoint& screen) { return pixel_of(view, point, screen); }).value_or(std::numeric_limits<double>::infinity());
                         }));
    ON_PolylineCurve polyline;
    if (std::isfinite(pixel) && RhinoConvertCurveToPolyline(curve, 0, 0, std::numbers::pi / 90.0, 0.0, 0.0, 0.25 * pixel, 0.0, 0.0, polyline, true, &drawn)) {
        append_stroke(view, elements_of(polyline.m_pline.Array(), polyline.m_pline.UnsignedCount()).value_or(std::span<const ON_3dPoint>{}), on, off, seen->before, lines);
    }
}

auto dash_strokes(const Reader& reader, Primitive_cache& built, const Look& look, const View& view, const CRhinoDisplayPipeline& pipeline) -> void {
    const double on = look.dash_on * look.dpi;
    const double off = look.dash_off * look.dpi;
    ON_SHA1 sha1 = hash_of(reader, built, view);
    sha1.AccumulateDouble(on);
    sha1.AccumulateDouble(off);
    const ON_SHA1_Hash digest = sha1.Hash();
    if (!(on > 0.0) || digest == std::exchange(built.marks.dashed, digest)) {
        return;
    }
    built.marks.dashes.clear();
    for (const Stroke& stroke : built.strokes) {
        dash(view, pipeline, *stroke.curve, on, off, built.marks.dashes);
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

auto rank_of(const Ruler_context& context, const rasm_rhino_graduation& graduation, std::span<const double> marked) -> std::optional<Rank> {
    const rasm_rhino_ruler& ruler = context.ruler;
    const rasm_rhino_style& lettering = context.lettering;
    const bool regular = graduation.marks.count == 0U;
    const double step = graduation.step;
    const double least = ruler.spacing * context.dpi;
    const double first = regular ? std::ceil((context.visible.Min() / step) - ON_SQRT_EPSILON) : 0.0;
    const double count = regular ? std::floor((context.visible.Max() / step) + ON_SQRT_EPSILON) - first + 1.0
                                 : static_cast<double>(std::ranges::count_if(marked, [&context](double mark) { return context.visible.Includes(mark); }));
    if (!(count <= (context.length / least) + 2.0)) {
        return std::nullopt;
    }
    std::vector<Major> majors =
        regular ? std::views::indices(static_cast<std::size_t>(std::max(count, 0.0))) | std::views::transform([&](std::size_t index) {
                      const double value = (first + static_cast<double>(index)) * step;
                      return Major{.value = value, .index = std::round((value - context.track.get().range[0]) / step)};
                  }) | std::ranges::to<std::vector>()
                : std::views::zip_transform([](std::size_t index, double value) { return Major{.value = value, .index = static_cast<double>(index)}; }, std::views::indices(marked.size()), marked)
                      | std::views::filter([&context](const Major& major) { return context.visible.Includes(major.value); })
                      | std::ranges::to<std::vector>();
    std::ranges::sort(majors, {}, &Major::value);
    const double opening = majors.empty() ? 0.0 : majors.front().value;
    std::erase_if(majors, [&](const Major& major) { return !within_turn(context.track, opening, major.value); });
    std::vector<double> values = majors | std::views::transform(&Major::value) | std::ranges::to<std::vector>();
    std::vector<double> parameters = parameters_of(context.track, values);
    std::vector<ON_2dPoint> screen =
        points_at(context.track, parameters) | std::views::transform([&context](const ON_3dPoint& point) { return flat_of(context.view, point); }) | std::ranges::to<std::vector>();
    std::vector<Run> runs = magic_enum::enum_flags_test(ruler.flags, rasm_rhino_ruler_flags_labels)
                                ? majors | std::views::transform([&](const Major& major) {
                                      return measure(tick_label_of(context.reader.list(), graduation, major.value, major.index, context.view.get().document),
                                                     context.reader.rows().fonts[lettering.font].get(),
                                                     context.height,
                                                     lettering.tracking * context.dpi,
                                                     lettering.flags);
                                  }) | std::ranges::to<std::vector>()
                                : std::vector<Run>{};
    const double spacing =
        runs.empty() ? least : std::max(least, std::ranges::max(runs | std::views::transform([](const Run& run) { return run.max.x - run.min.x; })) + (label_clearance * context.dpi));
    return Rank{.graduation = graduation, .values = std::move(values), .parameters = std::move(parameters), .screen = std::move(screen), .runs = std::move(runs), .spacing = spacing};
}

// --- [TICKS]

auto across_of(const ON_Curve& curve, const rasm_rhino_ruler& ruler, const View& view, double parameter) -> std::optional<Ruler_frame> {
    ON_3dPoint point;
    ON_3dVector tangent;
    if (!std::isfinite(parameter) || !curve.EvTangent(parameter, point, tangent)) {
        return std::nullopt;
    }
    ON_Plane frame;
    const ON_3dVector facing = magic_enum::enum_flags_test(ruler.flags, rasm_rhino_ruler_flags_faces_plane) ? ON_CrossProduct(frame_of(ruler.plane).zaxis, tangent).UnitVector()
                               : magic_enum::enum_flags_test(ruler.flags, rasm_rhino_ruler_flags_faces_normal) && curve.FrameAt(parameter, frame) ? frame.yaxis.UnitVector()
                                                                                                                                                  : ON_3dVector::ZeroVector;
    return screen_of(view, point).and_then([&](const ON_3dPoint& screen) {
        const double pixel = pixel_of(view, point, screen);
        return screen_of(view, point + (tangent * pixel)).transform([&](const ON_3dPoint& ahead) {
            const ON_2dVector step{ahead.x - screen.x, ahead.y - screen.y};
            const double foreshortening = step.Length();
            const ON_2dVector along = foreshortening > ON_ZERO_TOLERANCE ? step / foreshortening : ON_2dVector{1.0, 0.0};
            return Ruler_frame{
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

auto reach_of(const Ruler_context& context, const Ruler_frame& across, double side, double length) -> ON_3dPoint {
    return across.facing.IsZero() ? context.view.get().local * (across.screen + (across.left * (side * length))) : across.point + (across.facing * (side * length * across.pixel));
}

auto label_side_of(const rasm_rhino_ruler& ruler) noexcept -> double {
    return magic_enum::enum_flags_test(ruler.flags, rasm_rhino_ruler_flags_right) && !magic_enum::enum_flags_test(ruler.flags, rasm_rhino_ruler_flags_left) ? 1.0 : -1.0;
}

auto label_direction_of(const rasm_rhino_ruler& ruler, const View& view, const Ruler_frame& across) -> ON_2dVector {
    const double side = label_side_of(ruler);
    const ON_2dVector flat = across.left * side;
    return across.facing.IsZero() ? flat
                                  : screen_of(view, across.point + (across.facing * (side * across.pixel)))
                                        .and_then([&across](const ON_3dPoint& ahead) {
                                            ON_2dVector toward{ahead.x - across.screen.x, ahead.y - across.screen.y};
                                            return toward.Unitize() ? std::optional{toward} : std::nullopt;
                                        })
                                        .value_or(flat);
}

auto outward_of(const Ruler_frame& across, const ON_2dVector& direction) -> ON_2dVector { return across.left * std::copysign(1.0, across.left * direction); }

auto mark_of(const Ruler_context& context, const Run& run, std::uint32_t index, double fade, const Ruler_frame& across) -> Mark {
    const rasm_rhino_ruler& ruler = context.ruler;
    const rasm_rhino_style& lettering = context.lettering;
    const double side = label_side_of(ruler);
    const double tick = magic_enum::enum_flags_test(ruler.flags, side < 0.0 ? rasm_rhino_ruler_flags_right : rasm_rhino_ruler_flags_left)
                            ? screen_of(context.view, reach_of(context, across, side, ruler.major * context.dpi))
                                  .transform([&across](const ON_3dPoint& end) { return ON_2dPoint{end}.DistanceTo(across.screen); })
                                  .value_or(0.0)
                            : 0.0;
    const ON_2dVector normal = label_direction_of(ruler, context.view, across);
    const bool rotated = magic_enum::enum_flags_test(ruler.flags, rasm_rhino_ruler_flags_aligned_labels) && across.foreshortening >= align_limit;
    const double heading = std::atan2(-across.along.y, across.along.x);
    const double angle = !rotated ? 0.0 : heading > std::numbers::pi / 2.0 ? heading - std::numbers::pi : heading < -std::numbers::pi / 2.0 ? heading + std::numbers::pi : heading;
    const ON_BoundingBox plate = anchor_of(run, ON_2dPoint::Origin, 0.0, lettering, context.dpi).box;
    const double extent = ON_PlaneEquation::CreateFromPointAndNormal(plate.Center(), rotated ? ON_3dVector::YAxis : ON_3dVector{normal}).MaximumValueAt(plate);
    ON_2dVector middle{plate.Center()};
    middle.Rotate(-angle);
    const ON_2dPoint on{across.screen};
    const Anchor anchor = anchor_of(run, on + (normal * (tick + (lettering.gap * context.dpi) + extent)) - middle, angle, lettering, context.dpi);
    return Mark{
        .anchor = anchor,
        .reach = ON_PlaneEquation::CreateFromPointAndNormal(on, outward_of(across, normal)).MaximumValueAt(anchor.box),
        .fade = fade,
        .run = index,
    };
}

auto ticks_of(const Ruler_context& context, const Rank& rank) -> std::vector<Tick> {
    const rasm_rhino_graduation& graduation = rank.graduation;
    const rasm_rhino_ruler& ruler = context.ruler;
    const double step = graduation.step;
    const double major = ruler.major * context.dpi;
    const double divisions = graduation.divisions;
    const double first = std::floor(context.visible.Min() / step);
    const std::vector<ON_Interval> intervals =
        graduation.marks.count == 0U
            ? std::views::indices(static_cast<std::size_t>(std::floor(context.visible.Max() / step) - first + 1.0)) | std::views::transform([first, step](std::size_t multiple) {
                  const double start = (first + static_cast<double>(multiple)) * step;
                  return ON_Interval{start, start + step};
              }) | std::ranges::to<std::vector>()
            : rank.values | std::views::pairwise_transform([](double from, double to) { return ON_Interval{from, to}; }) | std::ranges::to<std::vector>();
    const double shortest = std::max(std::min(ruler.medium, ruler.minor), 1.0) * context.dpi;
    const bool room = static_cast<double>(intervals.size()) * std::max(divisions - 1.0, 0.0) * shortest <= context.length;
    std::vector<Tick> ticks = rank.values | std::views::transform([major](double value) { return Tick{.value = value, .length = major, .fixed = true}; }) | std::ranges::to<std::vector>();
    ticks.append_range(
        std::array{context.drawn.Min(), context.drawn.Max()}
        | std::views::filter([&rank, &context](double end) { return context.visible.Includes(end) && std::ranges::none_of(rank.values, [end](double value) { return equal(value, end); }); })
        | std::views::transform([major](double end) { return Tick{.value = end, .length = major, .fixed = true}; }));
    const std::vector<Tick> divided =
        !room ? std::vector<Tick>{}
              : intervals
                    | std::views::transform([&](const ON_Interval& interval) {
                          return std::views::iota(1U, std::max(graduation.divisions, 1U)) | std::views::transform([&ruler, &context, &graduation, divisions, interval](std::uint32_t part) {
                                     return Tick{
                                         .value = interval.ParameterAt(part / divisions),
                                         .length = (2U * part == graduation.divisions ? ruler.medium : ruler.minor) * context.dpi,
                                     };
                                 });
                      })
                    | std::views::join
                    | std::views::filter(
                        [&](const Tick& tick) { return context.visible.Includes(tick.value) && std::ranges::none_of(ticks, [&tick](const Tick& held) { return equal(held.value, tick.value); }); })
                    | std::ranges::to<std::vector>();
    ticks.append_range(divided);
    std::ranges::sort(ticks, {}, &Tick::value);
    const double opening = ticks.empty() ? 0.0 : ticks.front().value;
    std::erase_if(ticks, [&](const Tick& tick) { return !within_turn(context.track, opening, tick.value); });
    return ticks;
}

auto rule_ticks(const Ruler_context& context, const Rank& rank, Marks& marks) -> void {
    const std::vector<Tick> ticks = ticks_of(context, rank);
    const std::vector<double> values = ticks | std::views::transform(&Tick::value) | std::ranges::to<std::vector>();
    const std::vector<std::optional<Ruler_frame>> crossings =
        parameters_of(context.track, values)
        | std::views::transform([&context](double parameter) { return across_of(context.track.get().curve, context.ruler, context.view, parameter); })
        | std::ranges::to<std::vector>();
    const std::vector<ON_2dPoint> screen = crossings
                                           | std::views::transform([](const std::optional<Ruler_frame>& across) {
                                                 return across.transform([](const Ruler_frame& held) { return ON_2dPoint{held.screen}; }).value_or(ON_2dPoint::UnsetPoint);
                                             })
                                           | std::ranges::to<std::vector>();
    const std::array<std::optional<double>, 2> sides{
        magic_enum::enum_flags_test(context.ruler.get().flags, rasm_rhino_ruler_flags_left) ? std::optional{1.0} : std::nullopt,
        magic_enum::enum_flags_test(context.ruler.get().flags, rasm_rhino_ruler_flags_right) ? std::optional{-1.0} : std::nullopt,
    };
    for (const auto [index, tick, across] : std::views::zip(std::views::indices(ticks.size()), ticks, crossings)) {
        if (across && (tick.fixed || !is_crowded(screen, index, tick.length))) {
            marks.lines.append_range(sides | std::views::join | std::views::transform([&](double side) { return ON_Line{across->point, reach_of(context, *across, side, tick.length)}; }));
            marks.values.push_back(tick.value);
        }
    }
}

auto rule_labels(const Ruler_context& context, const Rank& rank, bool emerging, std::span<const double> covered, Marks& marks) -> void {
    const ON_4iRect& port = context.view.get().port;
    for (const auto [index, value, parameter, run] : std::views::zip(std::views::indices(rank.values.size()), rank.values, rank.parameters, rank.runs)) {
        const double fade = emerging ? fade_of(rank.screen, index, port, rank.spacing) : 1.0;
        const bool shown = fade > 0.0 && inside(port, rank.screen[index]) && std::ranges::none_of(covered, [value](double held) { return equal(held, value); });
        if (const std::optional<Ruler_frame> across = shown ? across_of(context.track.get().curve, context.ruler, context.view, parameter) : std::nullopt) {
            marks.labels.push_back(mark_of(context, run, static_cast<std::uint32_t>(marks.runs.size()), fade, *across));
            marks.runs.push_back(run);
        }
    }
}

auto rule(const Reader& reader, const rasm_rhino_ruler& ruler, const CRhinoDisplayPipeline& pipeline, const View& view, Primitive_cache& built) -> void {
    const Rows& rows = reader.rows();
    const Evaluation& evaluation = reader.evaluation();
    const rasm_rhino_style& lettering = style_of(reader, ruler.label_style);
    const double height = evaluate(reader, std::span{lettering.states}[reader.placement().state].font_size) * evaluation.dpi;
    Marks& marks = built.marks;
    ON_SHA1 sha1 = hash_of(reader, built, view);
    sha1.AccumulateSubHash(evaluation.formatting);
    sha1.AccumulateBool(evaluation.dark);
    sha1.AccumulateDouble(height);
    const ON_SHA1_Hash digest = sha1.Hash();
    if (digest == std::exchange(marks.digest, digest)) {
        return;
    }
    marks.lines.clear();
    marks.runs.clear();
    marks.labels.clear();
    marks.values.clear();
    const auto [low, high] = std::ranges::minmax({evaluate(reader, ruler.drawn_from), evaluate(reader, ruler.drawn_to)});
    const ON_Interval drawn{low, high};
    const std::optional<Track> track = track_of(reader, rows.rails[ruler.rail]);
    if (!track) {
        return;
    }
    const std::optional<Sight> seen = sight_of(points_at(*track, parameters_of(*track, stations_of(drawn) | std::ranges::to<std::vector>())), view, pipeline);
    if (!seen) {
        return;
    }
    const Ruler_context context{
        .reader = reader,
        .track = *track,
        .view = view,
        .ruler = ruler,
        .lettering = lettering,
        .drawn = drawn,
        .visible = drawn.ParameterAt(seen->range),
        .height = height,
        .length = seen->length,
        .dpi = evaluation.dpi,
    };
    std::optional<Rank> ticked;
    std::optional<Rank> finer;
    bool spaced = false;
    for (const rasm_rhino_graduation& graduation : slice(rows.graduations, ruler.graduations)) {
        const std::span<const rasm_rhino_scalar> stated = slice(rows.scalars, graduation.marks);
        std::optional<Rank> rank =
            rank_of(context, graduation, stated | std::views::transform([&reader](const rasm_rhino_scalar& mark) { return evaluate(reader, mark); }) | std::ranges::to<std::vector>());
        if (rank) {
            spaced = fits(rank->screen, view.port, rank->spacing);
            finer = std::exchange(ticked, std::move(rank));
        }
        if (spaced) {
            break;
        }
    }
    if (!ticked) {
        return;
    }
    rule_ticks(context, *ticked, marks);
    if (spaced) {
        rule_labels(context, *ticked, false, {}, marks);
    }
    if (spaced && finer) {
        rule_labels(context, *finer, true, ticked->values, marks);
    }
}

}

// --- [RULERS]

auto sample(const Reader& reader, const rasm_rhino_rail& rail, std::span<const double> values, std::span<ON_3dPoint> points, std::span<ON_3dVector> tangents) -> void {
    const std::optional<Track> track = track_of(reader, rail);
    const std::vector<double> parameters = track ? parameters_of(*track, values) : std::vector<double>(values.size(), ON_DBL_QNAN);
    for (auto&& [parameter, point, tangent] : std::views::zip(parameters, points, tangents)) {
        const bool evaluated = track && std::isfinite(parameter) && track->curve.get().EvTangent(parameter, point, tangent);
        point = evaluated ? point : ON_3dPoint::UnsetPoint;
        tangent = evaluated ? tangent : ON_3dVector::ZeroVector;
    }
}

auto ruler_curve_of(const Reader& reader, const rasm_rhino_ruler& ruler) -> std::unique_ptr<ON_Curve> {
    std::optional<Track> track = track_of(reader, reader.rows().rails[ruler.rail]);
    if (!track) {
        return nullptr;
    }
    const auto fraction = [&track](double value) { return fraction_of(track->range, track->logarithmic, value); };
    const auto [from, to] = std::ranges::minmax({evaluate(reader, ruler.drawn_from), evaluate(reader, ruler.drawn_to)}, {}, fraction);
    const std::vector<double> parameters = parameters_of(*track, std::array{from, to});
    std::unique_ptr<ON_Curve> curve = track->built ? std::move(track->built) : std::unique_ptr<ON_Curve>{track->curve.get().DuplicateCurve()};
    const bool whole = track->closed && fraction(to) - fraction(from) >= 1.0 - ON_SQRT_EPSILON;
    const bool wraps = track->closed && parameters[1] < parameters[0];
    const ON_Interval kept{parameters[0], wraps ? parameters[1] + curve->Domain().Length() : parameters[1]};
    const bool drawn = whole || (kept.IsIncreasing() && (!wraps || curve->ChangeClosedCurveSeam(parameters[0])) && curve->Trim(kept));
    return drawn ? std::move(curve) : nullptr;
}

auto marks_of(const Reader& reader, std::uint32_t primitive, const Look& look, const View& view, const CRhinoDisplayPipeline& pipeline) -> const Marks& {
    Primitive_cache& built = reader.cache(primitive);
    const rasm_rhino_primitive& row = reader.rows().primitives[primitive];
    const View placed = view_in(view, pipeline.ModelTransform());
    if (row.kind == rasm_rhino_primitive_kind_ruler) {
        rule(reader, row.data.ruler, pipeline, placed, built);
    }
    dash_strokes(reader, built, look, placed, pipeline);
    return built.marks;
}

auto margin_of(const Reader& reader, std::uint32_t primitive, const View& view, const std::optional<ON_3dPoint>& handle, double radius) -> std::optional<Margin> {
    const Primitive_cache& built = reader.cache(primitive);
    const rasm_rhino_ruler& ruler = reader.rows().primitives[primitive].data.ruler;
    if (built.strokes.empty() || built.marks.lines.empty()) {
        return std::nullopt;
    }
    const View placed = view_in(view, reader.placement().sized);
    const ON_Curve& curve = *built.strokes.front().curve;
    double parameter = 0.0;
    const bool found = handle ? curve.GetClosestPoint(reader.placement().inverse * *handle, &parameter) : curve.GetNormalizedArcLengthPoint(0.5, &parameter);
    const std::optional<Ruler_frame> across = found ? across_of(curve, ruler, placed, parameter) : std::nullopt;
    if (!across || (handle && flat_of(view, *handle).DistanceTo(across->screen) > radius)) {
        return std::nullopt;
    }
    const ON_2dPoint at{across->screen};
    const ON_2dVector outward = outward_of(*across, label_direction_of(ruler, placed, *across));
    const ON_2dVector along{outward.y, -outward.x};
    const Margin lettered{
        .at = at,
        .outward = outward,
        .extent = ON_Interval::EmptyInterval,
        .reach = std::ranges::fold_left(built.marks.labels | std::views::transform(&Mark::reach), 0.0, std::ranges::max),
    };
    return std::ranges::fold_left(built.marks.lines, lettered, [&](Margin held, const ON_Line& tick) {
        const ON_2dPoint base = flat_of(placed, tick.from);
        const ON_2dPoint tip = flat_of(placed, tick.to);
        if (base.IsValid() && tip.IsValid()) {
            held.extent.Union((base - at) * along);
            held.reach = std::max(held.reach, (tip - base) * outward);
        }
        return held;
    });
}

}
