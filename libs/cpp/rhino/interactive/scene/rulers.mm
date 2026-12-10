#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "rhino/interactive/scene/rulers.hpp"

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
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
#include <tuple>
#include <utility>
#include <vector>

#include "rhino/core/decoding.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/screen.hpp"

namespace rasm::rhino::scene {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t cull_chords = 64U;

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
    double size;
    double length;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TRACKS]

auto track_of(const Reader& reader, const rasm_rhino_rail& rail) -> std::optional<Track> {
    std::unique_ptr<ON_Curve> built = rail.places.count != 0U ? curve_of(reader, rail.places, rail.degree, rasm_rhino_path_flags{}) : nullptr;
    return borrowed(rail.places.count != 0U ? built.get() : &cast<ON_Curve>(reader.rows().geometries[rail.geometry])->get()).transform([&](const ON_Curve& curve) {
        return Track{
            .built = std::move(built),
            .curve = curve,
            .range = ON_Interval{evaluate(reader, rail.from), evaluate(reader, rail.to)},
            .by_length = magic_enum::enum_flags_test(rail.flags, rasm_rhino_rail_flags_by_length),
            .logarithmic = magic_enum::enum_flags_test(rail.flags, rasm_rhino_rail_flags_logarithmic),
            .closed = curve.IsClosed(),
        };
    });
}

template <typename Item>
auto first_turn_of(const Track& track, std::vector<Item> items) -> std::vector<Item> {
    std::ranges::sort(items, {}, &Item::value);
    const double opening = items.empty() ? 0.0 : fraction_of(track.range, track.logarithmic, items.front().value);
    std::erase_if(items, [&track, opening](const Item& item) { return track.closed && !(std::fabs(fraction_of(track.range, track.logarithmic, item.value) - opening) < 1.0 - ON_SQRT_EPSILON); });
    return items;
}

auto parameters_of(const Track& track, std::span<const double> values) -> std::vector<double> {
    const ON_Curve& curve = track.curve;
    std::vector<double> parameters = values
                                     | std::views::transform([&track, domain = curve.Domain()](double value) {
                                           const double raw = fraction_of(track.range, track.logarithmic, value);
                                           const double normalized = track.closed ? raw - std::floor(raw) : std::clamp(raw, 0.0, 1.0);
                                           return !ON_IsValid(raw) ? ON_DBL_QNAN : track.by_length ? normalized : domain.ParameterAt(normalized);
                                       })
                                     | std::ranges::to<std::vector>();
    const auto length_at = [&parameters](std::size_t index) { return parameters[index]; };
    std::vector<std::size_t> order = std::views::indices(track.by_length ? parameters.size() : 0U)
                                     | std::views::filter([&length_at](std::size_t index) { return std::isfinite(length_at(index)); })
                                     | std::ranges::to<std::vector>();
    std::ranges::sort(order, {}, length_at);
    const std::vector<double> lengths = order | std::views::transform(length_at) | std::ranges::to<std::vector>();
    std::vector<double> found(order.size(), ON_DBL_QNAN);
    const bool measured = !order.empty() && curve.GetNormalizedArcLengthPoints(static_cast<int>(order.size()), lengths.data(), found.data());
    for (const auto [index, parameter] : std::views::zip(order, found)) {
        parameters[index] = measured ? parameter : ON_DBL_QNAN;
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
    const ON_4dPoint clip = view.device * ON_4dPoint{point};
    return point.IsValid() && clip.w > 0.0 ? std::optional{ON_3dPoint{clip}} : std::nullopt;
}

auto flat_of(const View& view, const ON_3dPoint& point) -> ON_2dPoint {
    return screen_of(view, point).transform([](const ON_3dPoint& screen) { return ON_2dPoint{screen}; }).value_or(ON_2dPoint::UnsetPoint);
}

auto view_in(View view, const ON_Xform& model) -> View {
    view.device = view.device * model;
    view.local = model.Inverse() * view.local;
    return view;
}

auto pixel_of(const View& view, const ON_3dPoint& point, const ON_3dPoint& screen) -> double { return (view.local * (screen + ON_3dVector::XAxis)).DistanceTo(point); }

auto projected_length(const View& view, std::span<const ON_3dPoint> points) -> double {
    return std::ranges::fold_left(points | std::views::pairwise_transform([&view](const ON_3dPoint& from, const ON_3dPoint& to) {
                                      const ON_2dPoint start = flat_of(view, from);
                                      const ON_2dPoint end = flat_of(view, to);
                                      return start.IsValid() && end.IsValid() ? start.DistanceTo(end) : 0.0;
                                  }),
                                  0.0,
                                  std::plus{});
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
    const auto between = [&](std::size_t from, std::size_t to) {
        return Sight{
            .range = ON_Interval{fraction(from), fraction(to)},
            .before = projected_length(view, points.first(from + 1U)),
            .length = projected_length(view, points.subspan(from, to - from + 1U)),
        };
    };
    return first == every.end() ? std::nullopt
                                : std::optional{between(*first - std::min<std::size_t>(*first, 1U), std::min(*std::ranges::find_last_if(first, every.end(), seen).begin() + 2U, chords))};
}

// --- [STROKES]

auto sides_of(const View& view, const ON_3dPoint& point) -> std::array<double, 5> {
    const ON_4dPoint clip = view.device * ON_4dPoint{point};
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

auto bounded_count(double raw, double limit) noexcept -> std::optional<std::size_t> {
    return std::isfinite(limit) && raw <= std::min(limit, 0x1p16) ? std::optional{static_cast<std::size_t>(std::max(raw, 0.0))} : std::nullopt;
}

auto dashes_of(const View& view [[clang::lifetimebound]], const ON_Line& crossing, double offset, double on, double period) {
    const double length = ON_2dPoint{crossing.from}.DistanceTo(crossing.to);
    return std::views::indices(bounded_count(std::ceil((length + offset) / period), (length / period) + 4.0).value_or(0U))
           | std::views::transform([offset, on, period, length](std::size_t dash) {
                 const double begin = (static_cast<double>(dash) * period) - offset;
                 return ON_Interval{std::max(begin, 0.0), std::min(begin + on, length)};
             })
           | std::views::filter(&ON_Interval::IsIncreasing)
           | std::views::transform(
               [&view, crossing, length](const ON_Interval& inked) { return ON_Line{view.local * crossing.PointAt(inked[0] / length), view.local * crossing.PointAt(inked[1] / length)}; });
}

auto append_stroke(const View& view, std::span<const ON_3dPoint> polyline, double on, double off, double phase, std::vector<ON_Line> lines) -> std::vector<ON_Line> {
    return std::ranges::fold_left(polyline | std::views::pairwise,
                                  std::pair{phase, std::move(lines)},
                                  [&view, on, period = on + off](auto held, const auto& chord) {
                                      const auto& [from, to] = chord;
                                      const std::array<double, 5> start = sides_of(view, from);
                                      const std::array<double, 5> end = sides_of(view, to);
                                      const auto at = [&](double along) { return screen_of(view, from + ((to - from) * along)).value_or(ON_3dPoint::UnsetPoint); };
                                      for (const ON_Interval& ahead : clip_interval_of(std::span{start}.first<1>(), std::span{end}.first<1>())) {
                                          const ON_2dPoint opening{at(ahead.Min())};
                                          for (const ON_Interval& shown : clip_interval_of(start, end)) {
                                              const ON_Line crossing{at(shown.Min()), at(shown.Max())};
                                              held.second.append_range(dashes_of(view, crossing, std::fmod(held.first + opening.DistanceTo(crossing.from), period), on, period));
                                          }
                                          held.first += opening.DistanceTo(at(ahead.Max()));
                                      }
                                      return held;
                                  })
        .second;
}

auto dash(const View& view, const CRhinoDisplayPipeline& pipeline, const ON_Curve& curve, double on, double off, std::vector<ON_Line> lines) -> std::vector<ON_Line> {
    const ON_Interval domain = curve.Domain();
    const std::optional<Sight> sight =
        sight_of(stations_of(domain) | std::views::transform([&curve](double parameter) { return curve.PointAt(parameter); }) | std::ranges::to<std::vector>(), view, pipeline);
    return std::ranges::fold_left(sight, std::move(lines), [&](std::vector<ON_Line> held, const Sight& seen) {
        ON_Interval drawn = domain.ParameterAt(seen.range);
        const double pixel =
            std::ranges::min(std::array{0.0, 0.5, 1.0} | std::views::transform([&](double fraction) {
                                 const ON_3dPoint point = curve.PointAt(drawn.ParameterAt(fraction));
                                 return screen_of(view, point).transform([&](const ON_3dPoint& screen) { return pixel_of(view, point, screen); }).value_or(std::numeric_limits<double>::infinity());
                             }));
        ON_PolylineCurve polyline;
        return std::isfinite(pixel) && RhinoConvertCurveToPolyline(curve, 0, 0, std::numbers::pi / 90.0, 0.0, 0.0, 0.25 * pixel, 0.0, 0.0, polyline, true, &drawn)
                   ? append_stroke(view, polyline.m_pline, on, off, seen.before, std::move(held))
                   : std::move(held);
    });
}

auto dash_strokes(const Reader& reader, Primitive_cache& built, const Look& look, const View& view, const CRhinoDisplayPipeline& pipeline, std::span<const std::optional<ON_Interval>> spans) -> void {
    const double on = look.dash_on * look.dpi;
    const double off = look.dash_off * look.dpi;
    ON_SHA1 sha1 = hash_of(reader, built, view);
    sha1.AccumulateDouble(on);
    sha1.AccumulateDouble(off);
    sha1.AccumulateDouble(look.extent);
    for (const auto [stroke, span] : std::views::zip(built.strokes, spans)) {
        const ON_Interval inked = span.value_or(ON_Interval::Nan);
        sha1.AccumulateUnsigned32(static_cast<std::uint32_t>(stroke.heads[0]));
        sha1.AccumulateUnsigned32(static_cast<std::uint32_t>(stroke.heads[1]));
        sha1.AccumulateDouble(inked[0]);
        sha1.AccumulateDouble(inked[1]);
    }
    if (const ON_SHA1_Hash digest = sha1.Hash(); on > 0.0 && digest != built.marks.dashed) {
        built.marks.dashes.clear();
        built.marks.dashes = std::ranges::fold_left(std::views::zip(built.strokes, spans), std::move(built.marks.dashes), [&](std::vector<ON_Line> lines, const auto& row) {
            const auto& [stroke, span] = row;
            return span ? dash(view, pipeline, ON_CurveProxy{stroke.curve.get(), *span}, on, off, std::move(lines))
                   : stroke.heads == std::array{ON_Arrowhead::arrow_type::None, ON_Arrowhead::arrow_type::None} ? dash(view, pipeline, *stroke.curve, on, off, std::move(lines))
                                                                                                                : std::move(lines);
        });
        built.marks.dashed = digest;
    }
}

// --- [RANKS]

auto inside(const ON_4iRect& port, const ON_2dPoint& point) noexcept -> bool { return point.x >= port.left && point.x <= port.right && point.y >= port.top && point.y <= port.bottom; }

auto room_of(std::span<const ON_2dPoint> screen, std::size_t index, std::optional<const ON_4iRect&> port) -> double {
    const auto room = [&](std::size_t neighbor) {
        return neighbor < screen.size() && (!port || inside(*port, screen[neighbor])) ? screen[index].DistanceTo(screen[neighbor]) : std::numeric_limits<double>::infinity();
    };
    return std::min(room(index - 1U), room(index + 1U));
}

auto rank_of(const Ruler_context& context, const rasm_rhino_graduation& graduation) -> std::optional<Rank> {
    const rasm_rhino_ruler& ruler = context.ruler;
    const bool regular = graduation.marks.count == 0U;
    const double step = graduation.step;
    const double least = ruler.spacing * context.reader.evaluation().dpi;
    const double first = regular ? std::ceil((context.visible.Min() / step) - ON_SQRT_EPSILON) : 0.0;
    std::vector<Major> marked = std::views::zip_transform(
                                    [&context](std::uint32_t index, const rasm_rhino_scalar& mark) {
                                        const double value = evaluate(context.reader, mark);
                                        return context.visible.Includes(value) ? std::optional{Major{.value = value, .index = static_cast<double>(index)}} : std::nullopt;
                                    },
                                    std::views::indices(graduation.marks.count),
                                    slice(context.reader.rows().scalars, graduation.marks))
                                | std::views::join
                                | std::ranges::to<std::vector>();
    const double count = regular ? std::floor((context.visible.Max() / step) + ON_SQRT_EPSILON) - first + 1.0 : static_cast<double>(marked.size());
    return bounded_count(count, (context.length / least) + 2.0).transform([&](std::size_t bounded) {
        const std::vector<Major> majors = first_turn_of(context.track,
                                                        regular ? std::views::indices(bounded) | std::views::transform([&](std::size_t index) {
                                                                      const double value = (first + static_cast<double>(index)) * step;
                                                                      return Major{.value = value, .index = std::round((value - context.track.get().range[0]) / step)};
                                                                  }) | std::ranges::to<std::vector>()
                                                                : std::move(marked));
        std::vector<double> values = majors | std::views::transform(&Major::value) | std::ranges::to<std::vector>();
        std::vector<double> parameters = parameters_of(context.track, values);
        std::vector<ON_2dPoint> screen =
            points_at(context.track, parameters) | std::views::transform([&context](const ON_3dPoint& point) { return flat_of(context.view, point); }) | std::ranges::to<std::vector>();
        std::vector<Run> runs = magic_enum::enum_flags_test(ruler.flags, rasm_rhino_ruler_flags_labels)
                                    ? majors | std::views::transform([&](const Major& major) {
                                          return measure(tick_label_of(context.reader.list(), graduation, major.value, major.index, context.view.get().document),
                                                         context.reader.rows(),
                                                         context.lettering,
                                                         context.size,
                                                         context.reader.evaluation().dpi);
                                      }) | std::ranges::to<std::vector>()
                                    : std::vector<Run>{};
        const double spacing =
            std::ranges::fold_left(runs | std::views::transform([&context](const Run& run) { return run.max.x - run.min.x + (16.0 * context.reader.evaluation().dpi); }), least, std::ranges::max);
        return Rank{.graduation = graduation, .values = std::move(values), .parameters = std::move(parameters), .screen = std::move(screen), .runs = std::move(runs), .spacing = spacing};
    });
}

// --- [TICKS]

auto across_of(const ON_Curve& curve, const rasm_rhino_ruler& ruler, const View& view, double parameter) -> std::optional<Ruler_frame> {
    ON_3dPoint point;
    ON_3dVector tangent;
    const bool evaluated = std::isfinite(parameter) && curve.EvTangent(parameter, point, tangent);
    return (evaluated ? screen_of(view, point) : std::nullopt).and_then([&](const ON_3dPoint& screen) {
        const double pixel = pixel_of(view, point, screen);
        return screen_of(view, point + (tangent * pixel)).transform([&](const ON_3dPoint& ahead) {
            const ON_2dVector step{ahead - screen};
            const double foreshortening = step.Length();
            const ON_2dVector along = foreshortening > ON_ZERO_TOLERANCE ? step / foreshortening : ON_2dVector{1.0, 0.0};
            ON_Plane frame;
            return Ruler_frame{
                .point = point,
                .screen = screen,
                .facing = magic_enum::enum_flags_test(ruler.flags, rasm_rhino_ruler_flags_faces_plane) ? ON_CrossProduct(frame_of(ruler.plane).zaxis, tangent).UnitVector()
                          : magic_enum::enum_flags_test(ruler.flags, rasm_rhino_ruler_flags_faces_normal) && curve.FrameAt(parameter, frame) ? frame.yaxis.UnitVector()
                                                                                                                                             : ON_3dVector::ZeroVector,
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
                                            const ON_2dVector toward = ON_2dVector{ahead - across.screen}.UnitVector();
                                            return toward.IsZero() ? std::nullopt : std::optional{toward};
                                        })
                                        .value_or(flat);
}

auto outward_of(const Ruler_frame& across, const ON_2dVector& direction) -> ON_2dVector { return across.left * std::copysign(1.0, across.left * direction); }

auto mark_of(const Ruler_context& context, const Run& run, std::uint32_t index, double fade, const Ruler_frame& across) -> Mark {
    const rasm_rhino_ruler& ruler = context.ruler;
    const rasm_rhino_style& lettering = context.lettering;
    const double side = label_side_of(ruler);
    const double tick = magic_enum::enum_flags_test(ruler.flags, side < 0.0 ? rasm_rhino_ruler_flags_right : rasm_rhino_ruler_flags_left)
                            ? screen_of(context.view, reach_of(context, across, side, ruler.major * context.reader.evaluation().dpi))
                                  .transform([&across](const ON_3dPoint& end) { return ON_2dPoint{end}.DistanceTo(across.screen); })
                                  .value_or(0.0)
                            : 0.0;
    const ON_2dVector normal = label_direction_of(ruler, context.view, across);
    const bool rotated = magic_enum::enum_flags_test(ruler.flags, rasm_rhino_ruler_flags_aligned_labels) && across.foreshortening >= 0.5;
    const double angle = rotated ? std::remainder(std::atan2(-across.along.y, across.along.x), std::numbers::pi) : 0.0;
    const ON_BoundingBox plate = anchor_of(run, ON_2dPoint::Origin, 0.0, lettering, context.reader.evaluation().dpi).box;
    const double extent = ON_PlaneEquation::CreateFromPointAndNormal(plate.Center(), rotated ? ON_3dVector::YAxis : ON_3dVector{normal}).MaximumValueAt(plate);
    ON_2dVector middle{plate.Center()};
    middle.Rotate(-angle);
    const ON_2dPoint on{across.screen};
    const Anchor anchor = anchor_of(run, on + (normal * (tick + (lettering.gap * context.reader.evaluation().dpi) + extent)) - middle, angle, lettering, context.reader.evaluation().dpi);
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
    const bool marked = graduation.marks.count != 0U;
    const double step = graduation.step;
    const double shortest = std::max(std::min(ruler.medium, ruler.minor), 1.0) * context.reader.evaluation().dpi;
    const double first = std::ceil(context.visible.Min() / step);
    const std::size_t intervals =
        marked ? std::ranges::size(rank.values | std::views::pairwise) : bounded_count(std::floor(context.visible.Max() / step) - first + 1.0, (context.length / shortest) + 2.0).value_or(0U);
    const std::uint32_t divisions = std::max(graduation.divisions, 1U);
    const std::uint32_t parts = static_cast<double>(intervals) * (divisions - 1U) * shortest <= context.length ? divisions : 1U;
    const auto fixed = [major = ruler.major * context.reader.evaluation().dpi](double value) { return Tick{.value = value, .length = major, .fixed = true}; };
    std::vector<Tick> ticks = rank.values | std::views::transform(fixed) | std::ranges::to<std::vector>();
    ticks.append_range(std::array{context.drawn.Min(), context.drawn.Max()}
                       | std::views::filter([&](double end) { return context.visible.Includes(end) && std::ranges::none_of(rank.values, std::bind_front(equal, end)); })
                       | std::views::transform(fixed));
    ticks.append_range(std::views::indices(intervals)
                       | std::views::transform([&](std::size_t index) {
                             const double start = marked ? rank.values[index] : (first + static_cast<double>(index)) * step;
                             const ON_Interval interval{start, marked ? rank.values[index + 1U] : start + step};
                             return std::views::iota(1U, parts) | std::views::transform([&ruler, &context, divisions, interval](std::uint32_t part) {
                                        return Tick{
                                            .value = interval.ParameterAt(static_cast<double>(part) / divisions),
                                            .length = (2U * part == divisions ? ruler.medium : ruler.minor) * context.reader.evaluation().dpi,
                                        };
                                    });
                         })
                       | std::views::join
                       | std::views::filter([&](const Tick& tick) { return context.visible.Includes(tick.value) && std::ranges::none_of(ticks, std::bind_front(equal, tick.value), &Tick::value); })
                       | std::ranges::to<std::vector>());
    return first_turn_of(context.track, std::move(ticks));
}

auto rule_ticks(const Ruler_context& context, const Rank& rank, Marks& marks) -> void {
    const rasm_rhino_ruler& ruler = context.ruler;
    const std::vector<Tick> ticks = ticks_of(context, rank);
    const std::vector<double> values = ticks | std::views::transform(&Tick::value) | std::ranges::to<std::vector>();
    const std::vector<std::optional<Ruler_frame>> crossings =
        parameters_of(context.track, values)
        | std::views::transform([&context, &ruler](double parameter) { return across_of(context.track.get().curve, ruler, context.view, parameter); })
        | std::ranges::to<std::vector>();
    const std::vector<ON_2dPoint> screen = crossings
                                           | std::views::transform([](const std::optional<Ruler_frame>& across) {
                                                 return across.transform([](const Ruler_frame& held) { return ON_2dPoint{held.screen}; }).value_or(ON_2dPoint::UnsetPoint);
                                             })
                                           | std::ranges::to<std::vector>();
    for (const auto [index, tick, across] : std::views::zip(std::views::indices(ticks.size()), ticks, crossings)) {
        if (across && (tick.fixed || room_of(screen, index, std::nullopt) >= tick.length)) {
            marks.lines.append_range(
                std::array{1.0, -1.0}
                | std::views::filter([&ruler](double side) { return magic_enum::enum_flags_test(ruler.flags, side < 0.0 ? rasm_rhino_ruler_flags_right : rasm_rhino_ruler_flags_left); })
                | std::views::transform([&](double side) { return ON_Line{across->point, reach_of(context, *across, side, tick.length)}; }));
            marks.values.push_back(tick.value);
        }
    }
}

auto rule_labels(const Ruler_context& context, const Rank& rank, std::span<const double> covered, Marks& marks) -> void {
    const ON_4iRect& port = context.view.get().port;
    for (const auto [index, value, parameter, run] : std::views::zip(std::views::indices(rank.values.size()), rank.values, rank.parameters, rank.runs)) {
        const double fade = std::clamp((2.0 * room_of(rank.screen, index, port) / rank.spacing) - 1.0, 0.0, 1.0);
        const bool shown = fade > 0.0 && inside(port, rank.screen[index]) && std::ranges::none_of(covered, std::bind_front(equal, value));
        for (const Ruler_frame& across : shown ? across_of(context.track.get().curve, context.ruler, context.view, parameter) : std::nullopt) {
            marks.labels.push_back(mark_of(context, run, static_cast<std::uint32_t>(marks.runs.size()), fade, across));
            marks.runs.push_back(run);
        }
    }
}

auto populate_marks(const Reader& reader, const rasm_rhino_ruler& ruler, const CRhinoDisplayPipeline& pipeline, const View& view, const rasm_rhino_style& lettering, double size, Marks& marks)
    -> void {
    const auto [low, high] = std::ranges::minmax({evaluate(reader, ruler.drawn_from), evaluate(reader, ruler.drawn_to)});
    const ON_Interval drawn{low, high};
    const std::optional<Track> track = track_of(reader, reader.rows().rails[ruler.rail]);
    const std::optional<Ruler_context> sighted = track.and_then([&](const Track& held) {
        return sight_of(points_at(held, parameters_of(held, stations_of(drawn) | std::ranges::to<std::vector>())), view, pipeline).transform([&](const Sight& sight) {
            return Ruler_context{
                .reader = reader,
                .track = held,
                .view = view,
                .ruler = ruler,
                .lettering = lettering,
                .drawn = drawn,
                .visible = drawn.ParameterAt(sight.range),
                .size = size,
                .length = sight.length,
            };
        });
    });
    for (const Ruler_context& context : sighted) {
        const auto [finer, ticked, spaced] = std::ranges::fold_left(
            slice(reader.rows().graduations, ruler.graduations), std::tuple<std::optional<Rank>, std::optional<Rank>, bool>{}, [&](auto held, const rasm_rhino_graduation& graduation) {
                auto& [_, prior, done] = held;
                std::optional<Rank> rank = done ? std::nullopt : rank_of(context, graduation);
                const bool fits = rank && std::ranges::all_of(std::views::indices(rank->screen.size()), [&](std::size_t index) {
                                      return !inside(view.port, rank->screen[index]) || room_of(rank->screen, index, view.port) >= rank->spacing;
                                  });
                return rank ? std::tuple{fits ? std::move(prior) : std::nullopt, std::move(rank), fits} : std::move(held);
            });
        for (const Rank& rank : ticked) {
            rule_ticks(context, rank, marks);
            if (spaced) {
                rule_labels(context, rank, {}, marks);
            }
            for (const Rank& covering : finer) {
                rule_labels(context, covering, rank.values, marks);
            }
        }
    }
}

auto rule(const Reader& reader, const rasm_rhino_ruler& ruler, const CRhinoDisplayPipeline& pipeline, const View& view, Primitive_cache& built) -> void {
    const Evaluation& evaluation = reader.evaluation();
    const rasm_rhino_style& lettering = style_of(reader, ruler.label_style);
    const double size = evaluate(reader, std::span{lettering.states}[reader.placement().state].font_size);
    Marks& marks = built.marks;
    ON_SHA1 sha1 = hash_of(reader, built, view);
    sha1.AccumulateSubHash(evaluation.formatting);
    sha1.AccumulateBool(evaluation.dark);
    sha1.AccumulateDouble(size);
    if (const ON_SHA1_Hash digest = sha1.Hash(); digest != marks.digest) {
        marks.lines.clear();
        marks.runs.clear();
        marks.labels.clear();
        marks.values.clear();
        populate_marks(reader, ruler, pipeline, view, lettering, size, marks);
        marks.digest = digest;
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
    return track_of(reader, reader.rows().rails[ruler.rail])
        .transform([&](Track track) {
            const auto fraction = [&track](double value) { return fraction_of(track.range, track.logarithmic, value); };
            const auto [from, to] = std::ranges::minmax({evaluate(reader, ruler.drawn_from), evaluate(reader, ruler.drawn_to)}, {}, fraction);
            const std::vector<double> parameters = parameters_of(track, std::array{from, to});
            std::unique_ptr<ON_Curve> curve = track.built ? std::move(track.built) : std::unique_ptr<ON_Curve>{track.curve.get().DuplicateCurve()};
            const bool whole = track.closed && fraction(to) - fraction(from) >= 1.0 - ON_SQRT_EPSILON;
            const bool wraps = track.closed && parameters[1] < parameters[0];
            const ON_Interval kept{parameters[0], wraps ? parameters[1] + curve->Domain().Length() : parameters[1]};
            const bool drawn = whole || (kept.IsIncreasing() && (!wraps || curve->ChangeClosedCurveSeam(parameters[0])) && curve->Trim(kept));
            return drawn ? std::move(curve) : nullptr;
        })
        .value_or(nullptr);
}

auto marks_of(const Reader& reader, std::uint32_t primitive, const Look& look, const View& view, const CRhinoDisplayPipeline& pipeline, std::span<const std::optional<ON_Interval>> spans)
    -> const Marks& {
    Primitive_cache& built = reader.cache(primitive);
    const View placed = view_in(view, pipeline.ModelTransform());
    for (const rasm_rhino_ruler& ruler : as<rasm_rhino_ruler>(reader.rows().primitives[primitive])) {
        rule(reader, ruler, pipeline, placed, built);
    }
    dash_strokes(reader, built, look, placed, pipeline, spans);
    return built.marks;
}

auto margin_of(const Reader& reader, std::uint32_t primitive, const View& view, const std::optional<ON_3dPoint>& handle, double radius) -> std::optional<Margin> {
    const Primitive_cache& built = reader.cache(primitive);
    const bool ruled = !built.strokes.empty() && !built.marks.lines.empty();
    const View placed = ruled ? view_in(view, reader.placement().sized) : view;
    return (ruled ? as<rasm_rhino_ruler>(reader.rows().primitives[primitive]) : std::nullopt)
        .and_then([&](const rasm_rhino_ruler& ruler) {
            const ON_Curve& curve = *built.strokes.front().curve;
            double parameter = 0.0;
            const bool found = handle ? curve.GetClosestPoint(reader.placement().inverse * *handle, &parameter) : curve.GetNormalizedArcLengthPoint(0.5, &parameter);
            return (found ? across_of(curve, ruler, placed, parameter) : std::nullopt)
                .and_then([&](const Ruler_frame& across) { return handle && flat_of(view, *handle).DistanceTo(across.screen) > radius ? std::nullopt : std::optional{across}; })
                .transform([&](const Ruler_frame& across) {
                    return Margin{
                        .at = ON_2dPoint{across.screen},
                        .outward = outward_of(across, label_direction_of(ruler, placed, across)),
                        .extent = ON_Interval::EmptyInterval,
                        .reach = std::ranges::fold_left(built.marks.labels | std::views::transform(&Mark::reach), 0.0, std::ranges::max),
                    };
                });
        })
        .transform([&](const Margin& lettered) {
            const ON_2dVector along{lettered.outward.y, -lettered.outward.x};
            return std::ranges::fold_left(built.marks.lines, lettered, [&](Margin held, const ON_Line& tick) {
                const ON_2dPoint base = flat_of(placed, tick.from);
                const ON_2dPoint tip = flat_of(placed, tick.to);
                if (base.IsValid() && tip.IsValid()) {
                    held.extent.Union((base - lettered.at) * along);
                    held.reach = std::max(held.reach, (tip - base) * lettered.outward);
                }
                return held;
            });
        });
}

}
