#include "rhino/interactive/scene/rulers.hpp"

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <flat_set>
#include <functional>
#include <limits>
#include <memory>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/projections.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/enumerations.hpp"

namespace rhino::interactive::scene {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Sight {
    ON_Interval range;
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
    double value{};
    double length{};
    bool fixed{};
    std::optional<Ruler_frame> across{};
};

struct Rank {
    std::size_t index;
    std::span<const Major> majors;
    std::vector<std::optional<Ruler_frame>> frames;
    double spacing;
};

struct Ranking {
    std::optional<Rank> crowded{};
    std::optional<Rank> fitted{};
    std::optional<Rank> ticks{};
};

struct Ruler_context {
    Reader reader;
    std::reference_wrapper<const Track> track;
    std::reference_wrapper<const View> view;
    std::reference_wrapper<const rhino_ruler> ruler;
    std::reference_wrapper<const rhino_style> lettering;
    ON_Interval drawn;
    ON_Interval visible;
    double size;
    double length;
    double dpi;
    std::uint32_t font;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TRACKS]

template <typename Item>
auto first_turn_of(const Track& track, std::vector<Item> items) -> std::vector<Item> {
    std::ranges::sort(items, {}, &Item::value);
    const double opening = items.empty() ? 0.0 : track.scale.fraction_of(items.front().value);
    std::erase_if(items, [&track, opening](const Item& item) { return track.closed && !(std::fabs(track.scale.fraction_of(item.value) - opening) < 1.0 - ON_SQRT_EPSILON); });
    return items;
}

auto position_of(const Track& track, const ON_Interval& reach, double value) -> double {
    const double warp = track.scale.warped(value);
    const double fraction = track.closed ? reach.NormalizedParameterAt(warp) : reach.ClampedNormalizedParameterAt(warp);
    return !ON_IsValid(fraction) ? ON_UNSET_VALUE : track.closed ? fraction - std::floor(fraction) : fraction;
}

auto parameter_of(const Track& track, double value) -> double {
    const double position = position_of(track, track.scale.reach(), value);
    double parameter = ON_UNSET_VALUE;
    return !ON_IsValid(position)                                            ? ON_UNSET_VALUE
           : !track.by_length                                               ? track.curve->Domain().ParameterAt(position)
           : track.curve->GetNormalizedArcLengthPoint(position, &parameter) ? parameter
                                                                            : ON_UNSET_VALUE;
}

auto parameters_of(const Track& track, std::ranges::forward_range auto values) -> std::vector<double> {
    auto positions = values | std::views::transform([&track, reach = track.scale.reach()](double value) { return position_of(track, reach, value); });
    const auto by_length = [&] {
        const auto lengths = positions | std::ranges::to<std::vector>();
        const auto measured = [&track](std::span<const double> ordered) {
            std::vector<double> found(ordered.size());
            const bool mapped = !ordered.empty() && track.curve->GetNormalizedArcLengthPoints(static_cast<int>(ordered.size()), ordered.data(), found.data());
            return mapped ? std::move(found) : std::vector<double>(ordered.size(), ON_UNSET_VALUE);
        };
        const auto reordered = [&] {
            const auto ordered = (lengths | std::views::filter(ON_IsValid) | std::ranges::to<std::flat_set<double>>()).extract();
            const auto found = measured(ordered);
            return lengths | std::views::transform([&](double length) {
                return ON_IsValid(length) ? found[static_cast<std::size_t>(std::ranges::lower_bound(ordered, length) - ordered.begin())] : ON_UNSET_VALUE;
            }) | std::ranges::to<std::vector>();
        };
        return std::ranges::all_of(lengths, ON_IsValid) && std::ranges::adjacent_find(lengths, std::ranges::greater_equal{}) == lengths.end() ? measured(lengths) : reordered();
    };
    const auto by_domain = [domain = track.curve->Domain()](double position) { return ON_IsValid(position) ? domain.ParameterAt(position) : ON_UNSET_VALUE; };
    return track.by_length ? by_length() : positions | std::views::transform(by_domain) | std::ranges::to<std::vector>();
}

auto point_at(const ON_Curve& curve, double parameter) -> ON_3dPoint { return ON_IsValid(parameter) ? curve.PointAt(parameter) : ON_3dPoint::UnsetPoint; }

// --- [VIEWS]

auto across_of(const ON_Curve& curve, const rhino_ruler& ruler, const View& view, double parameter) -> std::optional<Ruler_frame> {
    ON_3dPoint point;
    ON_3dVector tangent;
    return (ON_IsValid(parameter) && curve.EvTangent(parameter, point, tangent) ? projected(view.device, point) : std::nullopt).and_then([&](const ON_3dPoint& screen) {
        const double pixel = (view.local * (screen + ON_3dVector::XAxis)).DistanceTo(point);
        return projected(view.device, point + (tangent * pixel)).transform([&](const ON_3dPoint& ahead) {
            const ON_2dVector step{ahead - screen};
            const double foreshortening = step.Length();
            const ON_2dVector along = foreshortening > ON_ZERO_TOLERANCE ? step / foreshortening : ON_2dVector{1.0, 0.0};
            ON_Plane frame;
            return Ruler_frame{
                .point = point,
                .screen = screen,
                .facing = magic_enum::enum_flags_test(ruler.flags, rhino_ruler_flags_faces_plane) ? ON_CrossProduct(frame_of(ruler.plane).zaxis, tangent).UnitVector()
                          : magic_enum::enum_flags_test(ruler.flags, rhino_ruler_flags_faces_normal) && curve.FrameAt(parameter, frame) ? frame.yaxis.UnitVector()
                                                                                                                                        : ON_3dVector::ZeroVector,
                .along = along,
                .left = ON_2dVector{along.y, -along.x},
                .pixel = pixel,
                .foreshortening = foreshortening
            };
        });
    });
}

auto frames_of(const Ruler_context& context, std::ranges::forward_range auto values) -> std::vector<std::optional<Ruler_frame>> {
    return parameters_of(context.track, std::move(values))
           | std::views::transform([&context](double parameter) { return across_of(*context.track.get().curve, context.ruler, context.view, parameter); })
           | std::ranges::to<std::vector>();
}

auto sight_of(const Track& track, const ON_Interval& drawn, const View& view, const CRhinoDisplayPipeline& pipeline, double pitch) -> std::optional<Sight> {
    const double across = std::hypot(view.port.Width(), view.port.Height()) / std::max(pitch, 1.0);
    const double spans = static_cast<double>(track.curve->SpanCount()) * track.curve->Degree();
    const auto chords = static_cast<std::size_t>(std::ceil(std::max({across, spans, track.closed ? ON_2PI / ON_DEFAULT_ANGLE_TOLERANCE : 1.0})));
    const auto fraction = [chords](std::size_t station) { return static_cast<double>(station) / static_cast<double>(chords); };
    const std::vector<ON_3dPoint> points = parameters_of(track, std::views::indices(chords + 1U) | std::views::transform([&](std::size_t station) { return drawn.ParameterAt(fraction(station)); }))
                                           | std::views::transform([&track](double parameter) { return point_at(*track.curve, parameter); })
                                           | std::ranges::to<std::vector>();
    const auto seen = [&](std::size_t chord) {
        const ON_Line line{points[chord], points[chord + 1U]};
        return line.from.IsValid() && line.to.IsValid() && pipeline.IsVisible(line.BoundingBox());
    };
    const auto between = [&](std::size_t from, std::size_t to) {
        const auto flats =
            std::span{points}.subspan(from, to - from + 1U) | std::views::transform([&view](const ON_3dPoint& point) { return screen_point(view.device, point); }) | std::ranges::to<std::vector>();
        return Sight{
            .range = ON_Interval{fraction(from), fraction(to)},
            .length =
                std::ranges::fold_left(flats | std::views::pairwise_transform([](const auto& start, const auto& end) static { return start && end ? start->DistanceTo(*end) : 0.0; }), 0.0, std::plus{})
        };
    };
    const auto every = std::views::indices(chords);
    const auto first = std::ranges::find_if(every, seen);
    return first == every.end() ? std::nullopt
                                : std::optional{between(*first - std::min<std::size_t>(*first, 1U), std::min(*std::ranges::find_last_if(first, every.end(), seen).begin() + 2U, chords))};
}

// --- [RANKS]

auto inside(const ON_4iRect& port, const std::optional<Ruler_frame>& frame) noexcept -> bool {
    return frame && frame->screen.x >= port.left && frame->screen.x <= port.right && frame->screen.y >= port.top && frame->screen.y <= port.bottom;
}

auto room_of(std::span<const std::optional<Ruler_frame>> frames, std::size_t index, const ON_4iRect& port) -> double {
    const auto room = [&](const Ruler_frame& at, std::size_t neighbor) {
        return neighbor < frames.size() && inside(port, frames[neighbor]) ? ON_2dPoint{at.screen}.DistanceTo(ON_2dPoint{frames[neighbor]->screen}) : std::numeric_limits<double>::infinity();
    };
    return frames[index]
        .transform([&](const Ruler_frame& at) { return index == 0U ? room(at, 1U) : std::min(room(at, index - 1U), room(at, index + 1U)); })
        .value_or(std::numeric_limits<double>::infinity());
}

auto majors_of(const Ruler_context& context, const rhino_graduation& graduation) -> std::optional<std::vector<Major>> {
    const double step = graduation.step;
    const double limit = std::min(context.length / std::max(context.ruler.get().tick_spacing * context.dpi, 1.0) + 2.0, static_cast<double>(std::numeric_limits<int>::max()));
    const auto marked = [&] {
        std::vector<Major> majors = std::views::zip_transform(
                                        [&context](std::uint32_t index, const rhino_scalar& mark) {
                                            const double value = evaluate(context.reader, mark);
                                            return context.visible.Includes(value) ? std::optional{Major{.value = value, .index = static_cast<double>(index)}} : std::nullopt;
                                        },
                                        std::views::indices(graduation.marks.count),
                                        slice(context.reader.rows().scalars, graduation.marks))
                                    | std::views::join
                                    | std::ranges::to<std::vector>();
        return static_cast<double>(majors.size()) <= limit ? std::optional{std::move(majors)} : std::nullopt;
    };
    const auto regular = [&] {
        const double first = std::ceil((context.visible.Min() / step) - ON_SQRT_EPSILON);
        const double count = std::max(std::floor((context.visible.Max() / step) + ON_SQRT_EPSILON) - first + 1.0, 0.0);
        const auto marks = [&] {
            return std::views::indices(static_cast<std::size_t>(count)) | std::views::transform([&](std::size_t index) {
                const double value = (first + static_cast<double>(index)) * step;
                return Major{.value = value, .index = std::round((value - context.track.get().scale.range[0]) / step)};
            }) | std::ranges::to<std::vector>();
        };
        return count <= limit ? std::optional{marks()} : std::nullopt;
    };
    return (graduation.marks.count == 0U ? regular() : marked()).transform([&context](std::vector<Major> majors) { return first_turn_of(context.track, std::move(majors)); });
}

auto lettered(const Ruler_context& context, const rhino_graduation& graduation, std::vector<Major> majors, std::span<Major> held) -> std::vector<Major> {
    const Rows& rows = context.reader.rows();

    std::optional<std::function<ON_wString(const Major&)>> prepared;
    const auto written = [&](const Major& major) {
        const auto& write = prepared ? *prepared : prepared.emplace(tick_writer_of(rows, graduation, context.view.get().document));
        return measure(std::array{Word{.text = write(major), .font = context.font, .tabular = true}}, rows, context.lettering, context.size, context.dpi);
    };
    std::ranges::for_each(majors, [&](Major& major) {
        const auto found = std::ranges::lower_bound(held, major.value, {}, &Major::value);
        const bool kept = found != held.end() && found->run && identical(found->value, major.value) && identical(found->index, major.index);
        major.run = kept ? std::exchange(found->run, std::nullopt) : std::optional{written(major)};
    });
    return majors;
}

auto rank_of(const Ruler_context& context, std::size_t index, std::vector<Major>& held, double least, bool lettering) -> std::optional<Rank> {
    const rhino_graduation& graduation = slice(context.reader.rows().graduations, context.ruler.get().graduations)[index];
    return majors_of(context, graduation).transform([&](std::vector<Major> majors) {
        held = lettering ? lettered(context, graduation, std::move(majors), held) : std::move(majors);
        const double padding = 16.0 * context.dpi;
        return Rank{
            .index = index,
            .majors = held,
            .frames = frames_of(context, held | std::views::transform(&Major::value)),
            .spacing = std::ranges::fold_left(
                held | std::views::transform(&Major::run) | std::views::join | std::views::transform([padding](const Run& run) { return run.max.x - run.min.x + padding; }), least, std::ranges::max)
        };
    });
}

auto fits(const ON_4iRect& port, const Rank& rank) -> bool {
    return std::ranges::all_of(rank.frames | std::views::pairwise, [&](const auto& neighbors) {
        const auto& [left, right] = neighbors;
        return !inside(port, left) || !inside(port, right) || ON_2dPoint{left->screen}.DistanceToSquared(ON_2dPoint{right->screen}) >= rank.spacing * rank.spacing;
    });
}

auto ranking_of(const Ruler_context& context, std::span<std::vector<Major>> graduations, std::vector<Major>& unlettered, std::vector<Major>& spaced) -> Ranking {
    const ON_4iRect& port = context.view.get().port;
    const bool labeled = magic_enum::enum_flags_test(context.ruler.get().flags, rhino_ruler_flags_labels);
    const auto first_fitting = [&](std::size_t from, std::invocable<std::size_t> auto ranked) {
        return std::ranges::fold_left(std::views::iota(from, graduations.size()), Ranking{}, [&](Ranking held, std::size_t index) {
            std::optional<Rank> rank = held.fitted ? std::nullopt : std::invoke(ranked, index);
            const bool fitted = rank && fits(port, *rank);
            return !rank ? std::move(held) : fitted ? Ranking{.crowded = std::move(held.crowded), .fitted = std::move(rank)} : Ranking{.crowded = std::move(rank)};
        });
    };
    std::optional<Rank> ticks = first_fitting(0U, [&](std::size_t index) { return rank_of(context, index, unlettered, context.ruler.get().tick_spacing * context.dpi, false); }).fitted;
    Ranking labels = first_fitting(ticks ? ticks->index : graduations.size(),
        [&](std::size_t index) { return rank_of(context, index, labeled ? graduations[index] : spaced, context.ruler.get().spacing * context.dpi, labeled); });
    return Ranking{.crowded = labeled && labels.fitted ? std::move(labels.crowded) : std::nullopt, .fitted = std::move(labels.fitted), .ticks = std::move(ticks)};
}

// --- [TICKS]

auto ticks_on(const rhino_ruler& ruler, double side) noexcept -> bool { return magic_enum::enum_flags_test(ruler.flags, side < 0.0 ? rhino_ruler_flags_right : rhino_ruler_flags_left); }

auto reach_of(const View& view, const Ruler_frame& across, double side, double length) -> ON_3dPoint {
    return across.facing.IsZero() ? view.local * (across.screen + (across.left * (side * length))) : across.point + (across.facing * (side * length * across.pixel));
}

auto label_side_of(const rhino_ruler& ruler) noexcept -> double { return ticks_on(ruler, -1.0) && !ticks_on(ruler, 1.0) ? 1.0 : -1.0; }

auto label_direction_of(const rhino_ruler& ruler, const View& view, const Ruler_frame& across) -> ON_2dVector {
    const double side = label_side_of(ruler);
    const ON_2dVector flat = across.left * side;
    return across.facing.IsZero() ? flat
                                  : projected(view.device, across.point + (across.facing * (side * across.pixel)))
                                        .and_then([&across](const ON_3dPoint& ahead) {
                                            const ON_2dVector toward = ON_2dVector{ahead - across.screen}.UnitVector();
                                            return toward.IsZero() ? std::nullopt : std::optional{toward};
                                        })
                                        .value_or(flat);
}

auto outward_of(const Ruler_frame& across, const ON_2dVector& direction) -> ON_2dVector { return across.left * std::copysign(1.0, across.left * direction); }

auto length_of(const Ruler_context& context, const Ruler_frame& across, double length) -> double {
    const rhino_ruler& ruler = context.ruler;
    return ruler.reach > 0.0 ? context.reader.pointer()
                                   .transform([&](const ON_2dPoint& pointer) {
                                       const double near = std::clamp(1.0 - (pointer.DistanceTo(ON_2dPoint{across.screen}) / (ruler.reach * context.dpi)), 0.0, 1.0);
                                       return std::lerp(length, ruler.length * context.dpi, ruler.strength * near);
                                   })
                                   .value_or(length)
                             : length;
}

auto mark_of(const Ruler_context& context, const Rank& rank, std::size_t major, double fade, const Ruler_frame& across) -> Mark {
    const Run& run = *rank.majors[major].run;
    const rhino_ruler& ruler = context.ruler;
    const rhino_style& lettering = context.lettering;
    const View& view = context.view;
    const double side = label_side_of(ruler);
    const double tick = ticks_on(ruler, side) ? projected(view.device, reach_of(view, across, side, length_of(context, across, ruler.major * context.dpi)))
                                                    .transform([&across](const ON_3dPoint& end) { return ON_2dPoint{end}.DistanceTo(across.screen); })
                                                    .value_or(0.0)
                                              : 0.0;
    const ON_2dVector normal = label_direction_of(ruler, view, across);
    const bool rotated = magic_enum::enum_flags_test(ruler.flags, rhino_ruler_flags_aligned_labels) && across.foreshortening >= 0.5;
    const double angle = rotated ? std::remainder(std::atan2(-across.along.y, across.along.x), std::numbers::pi) : 0.0;
    const ON_BoundingBox plate = plate_of(run, lettering, context.dpi);
    const double extent = ON_PlaneEquation::CreateFromPointAndNormal(plate.Center(), rotated ? ON_3dVector::YAxis : ON_3dVector{normal}).MaximumValueAt(plate);
    const ON_2dPoint on{across.screen};
    const Anchor anchor = anchor_of(run, shifted(on + (normal * (tick + (lettering.gap * context.dpi) + extent)), angle, -ON_2dVector{plate.Center()}), angle, lettering, context.dpi);
    return Mark{
        .anchor = anchor, .reach = ON_PlaneEquation::CreateFromPointAndNormal(on, outward_of(across, normal)).MaximumValueAt(anchor.box), .fade = fade, .graduation = rank.index, .major = major
    };
}

auto ticks_of(const Ruler_context& context, const Ranking& ranking) -> std::vector<Tick> {
    const rhino_ruler& ruler = context.ruler;
    const std::span<const rhino_graduation> rungs = slice(context.reader.rows().graduations, ruler.graduations);
    const auto fixed = [major = ruler.major * context.dpi](double value, const std::optional<Ruler_frame>& across) { return Tick{.value = value, .length = major, .fixed = true, .across = across}; };
    const auto rung = [&](std::size_t index) { return rung_of(context.reader, ruler, rungs[index]); };
    const auto graded = [&](const Rank& finest) {
        const std::size_t coarsest = ranking.fitted.transform([](const Rank& rank) { return rank.index; }).value_or(rungs.size());
        const auto labelled = coarsest < rungs.size() ? std::optional{rung(coarsest)} : std::nullopt;
        const auto between = std::views::iota(finest.index + 1U, std::max(finest.index + 1U, coarsest)) | std::views::transform(rung) | std::ranges::to<std::vector>();
        return std::views::zip_transform(
                   [&](const Major& major, const std::optional<Ruler_frame>& across) {
                       const auto on = [&major](const auto& matches) { return matches(major.value).has_value(); };
                       return std::ranges::any_of(labelled, on) ? fixed(major.value, across)
                                                                : Tick{.value = major.value, .length = (std::ranges::any_of(between, on) ? ruler.medium : ruler.minor) * context.dpi, .across = across};
                   },
                   finest.majors,
                   finest.frames)
               | std::ranges::to<std::vector>();
    };
    const std::array ends{context.drawn.Min(), context.drawn.Max()};
    const std::span<const double> closed = std::span{ends}.first(magic_enum::enum_flags_test(ruler.flags, rhino_ruler_flags_open) ? 0UZ : ends.size());
    std::vector<Tick> ticks = ranking.ticks.transform(graded).value_or(std::vector<Tick>{});
    ticks.append_range(std::views::zip_transform(fixed, closed, frames_of(context, closed)) | std::views::filter([&context](const Tick& tick) { return context.visible.Includes(tick.value); }));
    return first_turn_of(context.track, std::move(ticks))
           | std::views::chunk_by([](const Tick& left, const Tick& right) static { return equal(left.value, right.value); })
           | std::views::transform([](const auto& same) { return *std::ranges::max_element(same, {}, &Tick::fixed); })
           | std::ranges::to<std::vector>();
}

auto rule_ticks(const Ruler_context& context, const Ranking& ranking, Marks& marks) -> void {
    const rhino_ruler& ruler = context.ruler;
    const Scale& scale = context.track.get().scale;
    const ON_Interval drawn_span{scale.fraction_of(context.drawn.Min()), scale.fraction_of(context.drawn.Max())};
    const auto along_drawn = [&](double value) { return drawn_span.ClampedNormalizedParameterAt(scale.fraction_of(value)); };
    const std::vector<Tick> ticks = ticks_of(context, ranking);
    const auto edge = [&](const Tick& tick, const Ruler_frame& at, double side) { return ticks_on(ruler, side) ? reach_of(context.view, at, side, length_of(context, at, tick.length)) : at.point; };
    marks.cells.append_range(
        std::views::pairwise(ticks)
        | std::views::take(magic_enum::enum_flags_test(ruler.flags, rhino_ruler_flags_cells) ? ticks.size() : 0UZ)
        | std::views::transform([&](const auto& pair) -> std::optional<Ruler_cell> {
              const auto& [first, second] = pair;
              const double spacing = second.value - first.value;
              const bool even = spacing > 0.0 && std::abs(std::remainder(std::round(first.value / spacing), 2.0)) < 0.5;
              return first.across && second.across && even
                         ? std::optional{Ruler_cell{
                               .corners = {edge(first, *first.across, -1.0), edge(second, *second.across, -1.0), edge(second, *second.across, 1.0), edge(first, *first.across, 1.0)},
                               .along = 0.5 * (along_drawn(first.value) + along_drawn(second.value))
                           }}
                         : std::nullopt;
          })
        | std::views::join);
    std::ranges::for_each(ticks, [&](const Tick& tick) {
        std::ranges::for_each(tick.across, [&](const Ruler_frame& crossing) {
            const double along = along_drawn(tick.value);
            const bool grid = magic_enum::enum_flags_test(ruler.flags, rhino_ruler_flags_grid);
            const auto sides = std::array{1.0, -1.0};
            std::ranges::for_each(sides | std::views::filter([&](double side) { return grid ? side > 0.0 : ticks_on(ruler, side); }), [&](double side) {
                marks.lines.push_back(grid ? ON_Line{crossing.point + ruler.across.t0 * crossing.facing, crossing.point + ruler.across.t1 * crossing.facing}
                                           : ON_Line{crossing.point, reach_of(context.view, crossing, side, length_of(context, crossing, tick.length))});
                marks.line_positions.push_back(along);
                marks.major.push_back(tick.fixed);
            });
            marks.values.push_back(tick.value);
        });
    });
}

auto rule_labels(const Ruler_context& context, const Rank& rank, std::span<const Major> covered, Marks& marks) -> void {
    const ON_4iRect& port = context.view.get().port;
    const auto already_shown = [covered](double value) {
        const auto found = std::ranges::lower_bound(covered, value, {}, &Major::value);
        return (found != covered.end() && equal(found->value, value)) || (found != covered.begin() && equal((found - 1)->value, value));
    };
    std::ranges::for_each(std::views::zip(std::views::indices(rank.majors.size()), rank.majors, rank.frames), [&](const auto& entry) {
        const auto& [index, major, frame] = entry;
        const double fade = std::clamp((2.0 * room_of(rank.frames, index, port) / rank.spacing) - 1.0, 0.0, 1.0);
        const bool shown = major.run && fade > 0.0 && inside(port, frame) && !already_shown(major.value);
        marks.labels.append_range((shown ? frame : std::nullopt).transform([&](const Ruler_frame& across) { return mark_of(context, rank, index, fade, across); }));
    });
}

auto rule(const Reader& reader, const rhino_ruler& ruler, const CRhinoDisplayPipeline& pipeline, const View& view, const Majors_key& key, std::span<std::vector<Major>> graduations, Marks& marks)
    -> void {
    const auto [low, high] = std::ranges::minmax({evaluate(reader, ruler.drawn_from), evaluate(reader, ruler.drawn_to)});
    const ON_Interval drawn{low, high};
    const auto sighted = track_of(reader, ruler.rail).and_then([&](const Track& track) {
        return sight_of(track, drawn, view, pipeline, ruler.tick_spacing * key.sizes.back()).transform([&](const Sight& sight) {
            return Ruler_context{
                .reader = reader,
                .track = track,
                .view = view,
                .ruler = ruler,
                .lettering = style_of(reader, ruler.label_style),
                .drawn = drawn,
                .visible = drawn.ParameterAt(sight.range),
                .size = key.sizes.front(),
                .length = sight.length,
                .dpi = key.sizes.back(),
                .font = key.font
            };
        });
    });
    marks.cells.clear();
    marks.lines.clear();
    marks.line_positions.clear();
    marks.major.clear();
    marks.labels.clear();
    marks.values.clear();
    std::ranges::for_each(sighted, [&](const Ruler_context& context) {
        std::vector<Major> unlettered;
        std::vector<Major> spaced;
        const Ranking ranking = ranking_of(context, graduations, unlettered, spaced);
        rule_ticks(context, ranking, marks);
        const std::span<const Rank> fitted{ranking.fitted};
        std::ranges::for_each(fitted.first(magic_enum::enum_flags_test(ruler.flags, rhino_ruler_flags_labels) ? fitted.size() : 0UZ), [&](const Rank& rank) {
            rule_labels(context, rank, {}, marks);
            std::ranges::for_each(ranking.crowded, [&](const Rank& finer) { rule_labels(context, finer, rank.majors, marks); });
        });
    });
}

}

// --- [RULERS]

auto rung_of(const Reader& reader, const rhino_ruler& ruler, const rhino_graduation& graduation) -> std::function<std::optional<double>(double)> {
    return [marks = slice(reader.rows().scalars, graduation.marks) | std::views::transform([&reader](const rhino_scalar& mark) { return evaluate(reader, mark); }) | std::ranges::to<std::vector>(),
               step = graduation.step,
               start = evaluate(reader, reader.rows().rails[ruler.rail].from)](double value) {
        const auto marked = [&] {
            const auto found = std::ranges::find_if(marks, [value](double mark) { return equal(mark, value); });
            return found == marks.end() ? std::nullopt : std::optional{static_cast<double>(found - marks.begin())};
        };
        const auto regular = [&] {
            const double nearest = step * std::round(value / step);
            return equal(value, nearest) ? std::optional{std::round((nearest - start) / step)} : std::nullopt;
        };
        return marks.empty() ? regular() : marked();
    };
}

auto track_of(const Reader& reader, std::uint32_t index) -> std::optional<const Track&> {
    const rhino_rail& rail = reader.rows().rails[index];
    const auto built = [&](const Track_key&) {
        auto curve = curve_of(reader, rail);
        const bool closed = curve && curve->IsClosed();
        return curve ? std::optional{Track{
                           .curve = std::move(curve),
                           .scale = {.range = ON_Interval{evaluate(reader, rail.from), evaluate(reader, rail.to)}, .curve = rail.curve},
                           .by_length = magic_enum::enum_flags_test(rail.flags, rhino_rail_flags_by_length),
                           .closed = closed
                       }}
                     : std::nullopt;
    };
    const Rail_track& held = current(reader.evaluation().tracks[index][std::to_underlying(reader.source())], Track_key{.defined = reader.list().defined, .values = digest_of(reader, rail)}, built);
    return held.track ? std::optional<const Track&>{*held.track} : std::nullopt;
}

auto sample(const Reader& reader, std::uint32_t rail, std::span<const double> values, std::span<ON_3dPoint> points, std::span<ON_3dVector> tangents) -> void {
    const std::optional<const Track&> track = track_of(reader, rail);
    const auto batch = track && values.size() > 1U ? parameters_of(*track, values) : std::vector<double>{};
    std::ranges::for_each(std::views::zip(std::views::indices(values.size()), points, tangents), [&](const auto& entry) {
        auto [index, point, tangent] = entry;
        const double parameter = !track ? ON_UNSET_VALUE : batch.empty() ? parameter_of(*track, values[index]) : batch[index];
        const bool evaluated = ON_IsValid(parameter) && track->curve->EvTangent(parameter, point, tangent);
        point = evaluated ? point : ON_3dPoint::UnsetPoint;
        tangent = evaluated ? tangent : ON_3dVector::ZeroVector;
    });
}

auto point_of(const Track& track, double value) -> std::optional<ON_3dPoint> { return valid(point_at(*track.curve, parameter_of(track, value))); }

auto ruler_curve_of(const Reader& reader, const rhino_ruler& ruler, const Track& track) -> std::unique_ptr<ON_Curve> {
    const auto fraction = [&track](double value) { return track.scale.fraction_of(value); };
    const auto [from, to] = std::ranges::minmax({evaluate(reader, ruler.drawn_from), evaluate(reader, ruler.drawn_to)}, {}, fraction);
    std::unique_ptr<ON_Curve> curve{track.curve->DuplicateCurve()};
    const bool whole = track.closed && fraction(to) - fraction(from) >= 1.0 - ON_SQRT_EPSILON;
    const auto trim = [&] {
        const double start = parameter_of(track, from);
        const double end = parameter_of(track, to);
        const bool wraps = track.closed && end < start;
        const ON_Interval kept{start, wraps ? end + curve->Domain().Length() : end};
        return ON_IsValid(start) && ON_IsValid(end) && kept.IsIncreasing() && (!wraps || curve->ChangeClosedCurveSeam(start)) && curve->Trim(kept);
    };
    return curve && (whole || trim()) ? std::move(curve) : nullptr;
}

auto marks_of(const Reader& reader, std::uint32_t primitive, const View& view, const CRhinoDisplayPipeline& pipeline) -> const Marks& {
    const auto ruler = as<rhino_ruler>(reader.rows().primitives[primitive]);
    const rhino_style& style = style_of(reader, ruler->label_style);
    const double size = evaluate(reader, std::span{style.states}[reader.placement().state].font_size);
    const View placed = view_in(view, pipeline.ModelTransform());
    Primitive_cache& built = reader.cache(primitive);
    const Marks_key key{
        .ruler = built.key,
        .majors = {.lettering = lettering_of(reader), .sizes = {size, reader.evaluation().dpi}, .primitive = primitive, .font = font_of(style, reader.placement().state)},
        .pointer = ruler->reach > 0.0 ? reader.pointer() : std::nullopt,
        .device = placed.device,
        .port = view.port
    };
    const auto remarked = [&] -> const Marks& {
        Lettered_majors& majors = current(built.marks.majors, key.majors, [&ruler](const Majors_key&) { return std::vector<std::vector<Major>>(ruler->graduations.count); });
        rule(reader, *ruler, pipeline, placed, key.majors, majors.graduations, built.marks);
        built.marks.key = key;
        return built.marks;
    };
    return built.marks.key == key ? built.marks : remarked();
}

auto margin_of(const Reader& reader, std::uint32_t primitive, const View& view) -> std::optional<Margin> {
    const Primitive_cache& built = reader.cache(primitive);
    const View placed = view_in(view, reader.placement().frame.sized);
    const auto beside = [&](const rhino_ruler& ruler) {
        const ON_Curve& curve = *built.strokes.front().curve;
        double parameter = ON_UNSET_VALUE;
        const bool found = curve.GetNormalizedArcLengthPoint(0.5, &parameter);
        return across_of(curve, ruler, placed, found ? parameter : ON_UNSET_VALUE).and_then([&](const Ruler_frame& across) {
            const ON_2dPoint at{across.screen};
            const ON_2dVector outward = outward_of(across, label_direction_of(ruler, placed, across));
            const ON_2dVector along{outward.y, -outward.x};
            const double labeled = std::ranges::fold_left(built.marks.labels | std::views::transform(&Mark::reach), 0.0, std::ranges::max);
            auto segments = built.marks.lines | std::views::transform([&placed](const ON_Line& tick) { return screen_line(placed.device, tick); }) | std::views::join;
            return std::ranges::fold_left(segments, std::optional<Margin>{}, [&](const std::optional<Margin>& held, const ON_Line& tick) {
                const double station = (tick.from - at) * along;
                Margin margin = held.value_or(Margin{.at = at, .outward = outward, .extent = ON_Interval{station, station}, .reach = labeled});
                margin.extent.Union(station);
                margin.reach = std::max(margin.reach, ON_2dVector{tick.Direction()} * outward);
                return std::optional{margin};
            });
        });
    };
    return (!built.strokes.empty() && !built.marks.lines.empty() ? as<rhino_ruler>(reader.rows().primitives[primitive]) : std::nullopt).and_then(beside);
}

}
