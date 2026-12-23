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
#include "rhino/interactive/scene/passes.hpp"
#include "rhino/interactive/scene/primitive_builds.hpp"
#include "rhino/interactive/scene/projections.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/enumerations.hpp"

namespace rhino::interactive::scene {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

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
    bool aligned;
};

struct Tick {
    double value{};
    double length{};
    bool fixed{};
    std::optional<Ruler_frame> across{};
};

struct Rank {
    std::size_t index;
    std::vector<Major> majors;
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
    std::span<const ON_PlaneEquation> clipping;
    ON_Interval drawn;
    ON_Interval fractions;
    ON_Interval visible;
    double size;
    double length;
    double dpi;
    std::uint32_t font;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TRACKS]

auto fractions_of(const Track& track, const ON_Interval& drawn) -> std::optional<ON_Interval> {
    return track.fraction_of(drawn[0]).and_then([&](double first) {
        return track.fraction_of(drawn[1]).transform(
            [&](double last) { return track.closed ? ON_Interval{first, std::clamp(last, first - 1.0, first + 1.0)} : ON_Interval{std::clamp(first, 0.0, 1.0), std::clamp(last, 0.0, 1.0)}; });
    });
}

auto position_of(const Track& track, double fraction) -> double { return track.closed ? fraction - std::floor(fraction) : std::clamp(fraction, 0.0, 1.0); }

auto parameter_at(const Track& track, double position) -> double {
    double parameter = ON_UNSET_VALUE;
    return !track.by_length || position <= 0.0 || position >= 1.0           ? track.curve->Domain().ParameterAt(position)
           : track.curve->GetNormalizedArcLengthPoint(position, &parameter) ? parameter
                                                                            : ON_UNSET_VALUE;
}

auto parameter_of(const Track& track, double value) -> double {
    return track.fraction_of(value).transform([&](double fraction) { return parameter_at(track, position_of(track, fraction)); }).value_or(ON_UNSET_VALUE);
}

auto parameters_of(const Track& track, std::ranges::forward_range auto values) -> std::vector<double> {
    auto positions = values | std::views::transform([&track](double value) {
        return track.fraction_of(value).transform([&track](double fraction) { return position_of(track, fraction); }).value_or(ON_UNSET_VALUE);
    });
    const auto by_length = [&] {
        const auto lengths = positions | std::ranges::to<std::vector>();
        const auto measured = [&track](std::span<const double> ordered) {
            const auto batched = [&] {
                std::vector<double> found(ordered.size());
                const bool mapped = !ordered.empty() && track.curve->GetNormalizedArcLengthPoints(static_cast<int>(ordered.size()), ordered.data(), found.data());
                return mapped ? std::move(found) : std::vector<double>(ordered.size(), ON_UNSET_VALUE);
            };
            return ordered.size() == 1U ? std::vector{parameter_at(track, ordered.front())} : batched();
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

}

auto track_of(const Reader& reader [[clang::lifetimebound]], std::uint32_t index) -> std::optional<const Track&> {
    const rhino_rail& rail = reader.rows().rails[index];
    const auto built = [&](const Track_key&) {
        auto curve = curve_of(reader, rail);
        const bool closed = curve && curve->IsClosed();
        return curve ? std::optional{Track{
                           .curve = std::move(curve),
                           .scale = {.range = ON_Interval{evaluate(reader, rail.from), evaluate(reader, rail.to)}, .curve = rail.curve},
                           .maps = station_maps(reader, rail),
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
    const ON_Interval authored{evaluate(reader, ruler.drawn_from), evaluate(reader, ruler.drawn_to)};
    const auto drawn = [&track](const ON_Interval& fractions) -> std::unique_ptr<ON_Curve> {
        std::unique_ptr<ON_Curve> curve{track.curve->DuplicateCurve()};
        const double start = parameter_at(track, position_of(track, fractions.Min()));
        const bool whole = track.closed && std::abs(fractions.Length()) >= 1.0 - ON_SQRT_EPSILON;
        const auto trim = [&] {
            const double end = parameter_at(track, position_of(track, fractions.Max()));
            const bool wraps = track.closed && end < start;
            const ON_Interval kept{start, wraps ? end + curve->Domain().Length() : end};
            return ON_IsValid(end) && kept.IsIncreasing() && (!wraps || curve->ChangeClosedCurveSeam(start)) && curve->Trim(kept);
        };
        const auto turn = [&] { return equal(start, curve->Domain().Min()) || curve->ChangeClosedCurveSeam(start); };
        return curve && ON_IsValid(start) && (whole ? turn() : trim()) ? std::move(curve) : nullptr;
    };
    const auto fractions = fractions_of(track, authored);
    return fractions && fractions->IsInterval() ? drawn(*fractions) : nullptr;
}

// --- [VIEWS]

namespace {

auto across_of(const ON_Curve& curve, const rhino_ruler& ruler, const View& view, double parameter, std::span<const ON_PlaneEquation> clipping = {}) -> std::optional<Ruler_frame> {
    ON_3dPoint point;
    ON_3dVector tangent;
    const bool sampled = ON_IsValid(parameter) && curve.EvTangent(parameter, point, tangent);
    const bool admitted = sampled && (!view.projection.clip || clip_interval(*view.projection.clip, ON_Line{point, point}, clipping));
    return (admitted ? projected(view.device, point) : std::nullopt).transform([&](const ON_3dPoint& screen) {
        auto direction = screen_rate(view.device, point, screen, tangent);
        const bool aligned = direction.Unitize();
        const ON_2dVector along = aligned ? direction : ON_2dVector::XAxis;
        ON_Plane frame;
        return Ruler_frame{
            .point = point,
            .screen = screen,
            .facing = magic_enum::enum_flags_test(ruler.flags, rhino_ruler_flags_faces_plane)                                       ? ON_CrossProduct(frame_of(ruler.plane).zaxis, tangent).UnitVector()
                      : magic_enum::enum_flags_test(ruler.flags, rhino_ruler_flags_faces_normal) && curve.FrameAt(parameter, frame) ? frame.yaxis.UnitVector()
                                                                                                                                    : ON_3dVector::ZeroVector,
            .along = along,
            .left = ON_2dVector{along.y, -along.x},
            .aligned = aligned
        };
    });
}

auto frames_of(const Ruler_context& context, std::ranges::forward_range auto values) -> std::vector<std::optional<Ruler_frame>> {
    return parameters_of(context.track, std::move(values))
           | std::views::transform([&context](double parameter) { return across_of(*context.track.get().curve, context.ruler, context.view, parameter, context.clipping); })
           | std::ranges::to<std::vector>();
}

auto viewport_span(const View& view, const ON_Line& line, std::span<const ON_PlaneEquation> clipping) -> std::optional<ON_Interval> {
    const auto visible = [&](const ON_Xform& clip) {
        const auto inset = [&](std::optional<ON_Interval> span, int axis) {
            return span.and_then([&](ON_Interval kept) {
                ON_Xform projection = clip;
                const std::span rows{projection.m_xform};
                std::swap(rows[2], rows[static_cast<std::size_t>(axis)]);
                const auto along = clip_interval(projection, line);
                return along && kept.Intersection(*along) && kept.IsIncreasing() ? std::optional{kept} : std::nullopt;
            });
        };
        return std::ranges::fold_left(std::array{0, 1}, clip_interval(clip, line, clipping), inset);
    };
    return view.projection.clip.transform(visible).value_or(std::optional{ON_Interval::ZeroToOne});
}

auto sight_of(const Track& track, const ON_Curve& curve, const ON_Interval& drawn, const ON_Interval& fractions, const View& view, std::span<const ON_PlaneEquation> clipping) -> std::optional<Sight> {
    const auto sampled = polyline_of(curve, curve.Domain());
    const auto measure = [&](Sight sight, int chord) {
        const ON_Line line = sampled->m_pline.Segment(chord);
        const ON_Interval domain{sampled->m_t[chord], sampled->m_t[chord + 1]};
        const auto visible = [&](const ON_Interval& span) {
            const auto screen = [&](double at) { return screen_point(view.device, line.PointAt(at)); };
            const auto first = screen(span.Min());
            const auto last = screen(span.Max());
            ON_Interval range = domain.ParameterAt(span);
            range.Union(sight.range);
            return Sight{.range = range, .length = sight.length + (first && last ? first->DistanceTo(*last) : 0.0)};
        };
        const auto clipped = viewport_span(view, line, clipping);
        return clipped ? visible(*clipped) : sight;
    };
    const Sight sight = std::ranges::fold_left(std::views::indices(sampled ? sampled->m_pline.SegmentCount() : 0), Sight{.range = ON_Interval::EmptyInterval, .length = 0.0}, measure);
    const auto value_range = [&] -> std::optional<Sight> {
        const ON_Interval domain = curve.Domain();
        const ON_Interval extent = sampled->Domain();
        const ON_Interval mapped{fractions.Min(), fractions.Max()};
        double length = 0.0;
        const bool measured = track.by_length && curve.GetLength(&length) && length > 0.0;
        const auto station = [&](int end) -> std::optional<double> {
            const double parameter = sight.range[end];
            const double authored = drawn[fractions.IsIncreasing() ? end : 1 - end];
            const double at = extent.ClampedNormalizedParameterAt(parameter);
            const ON_Interval walked{domain.Min(), extent.TransformParameterTo(domain, parameter)};
            double distance = 0.0;
            const bool endpoint = at <= 0.0 || at >= 1.0;
            return endpoint && track.fraction_of(authored) == mapped[end]             ? std::optional{authored}
                   : !track.by_length || endpoint                                     ? track.station_at(mapped.ParameterAt(at))
                   : measured && curve.GetLength(&distance, ON_SQRT_EPSILON, &walked) ? track.station_at(mapped.ClampedParameterAt(distance / length))
                                                                                      : std::nullopt;
        };
        const auto from = station(0);
        const auto to = station(1);
        return from && to ? std::optional{Sight{.range = ON_Interval{std::min(*from, *to), std::max(*from, *to)}, .length = sight.length}} : std::nullopt;
    };
    return sight.length > 0.0 ? value_range() : std::nullopt;
}

}

auto screen_rate(const ON_Xform& device, const ON_3dPoint& point, const ON_3dPoint& screen, const ON_3dVector& direction) -> ON_2dVector {
    const ON_4dPoint delta = device * ON_4dPoint{direction.x, direction.y, direction.z, 0.0};
    const ON_4dPoint origin = device * ON_4dPoint{point};
    return ON_2dVector{delta.x - screen.x * delta.w, delta.y - screen.y * delta.w} / origin.w;
}

// --- [RANKS]

namespace {

template <typename Item>
auto first_turn_of(const Ruler_context& context, std::vector<Item> items) -> std::vector<Item> {
    std::ranges::sort(items, {}, &Item::value);
    const Track& track = context.track;
    const auto offset = [&](const Item& item) { return track.fraction_of(item.value).transform([&](double at) { return std::abs(at - context.fractions[0]); }); };
    const bool seam =
        track.closed && std::abs(context.fractions.Length()) >= 1.0 - ON_SQRT_EPSILON && std::ranges::any_of(items, [&](const Item& item) { return offset(item).value_or(1.0) <= ON_SQRT_EPSILON; });
    std::erase_if(items, [&](const Item& item) { return !offset(item).transform([seam](double at) { return !seam || at < 1.0 - ON_SQRT_EPSILON; }).value_or(false); });
    return items;
}

auto inside(const ON_4iRect& port, const std::optional<Ruler_frame>& frame) noexcept -> bool {
    const auto [left, right] = std::minmax(port.left, port.right);
    const auto [top, bottom] = std::minmax(port.top, port.bottom);
    return frame && frame->screen.x >= left && frame->screen.x <= right && frame->screen.y >= top && frame->screen.y <= bottom;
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
        return !majors.empty() && static_cast<double>(majors.size()) <= limit ? std::optional{std::move(majors)} : std::nullopt;
    };
    const auto regular = [&] {
        const double first = std::ceil((context.visible.Min() / step) - ON_SQRT_EPSILON);
        const double count = std::max(std::floor((context.visible.Max() / step) + ON_SQRT_EPSILON) - first + 1.0, 0.0);
        const auto marks = [&](double origin) {
            return std::views::indices(static_cast<std::size_t>(count)) | std::views::transform([&](std::size_t index) {
                const double value = (first + static_cast<double>(index)) * step;
                return Major{.value = value, .index = std::round((value - origin) / step)};
            }) | std::ranges::to<std::vector>();
        };
        return count > 0.0 && count <= limit && context.drawn.IsInterval() ? context.track.get().station_at(0.0).transform(marks) : std::nullopt;
    };
    return (graduation.marks.count == 0U ? regular() : marked()).transform([&context](std::vector<Major> majors) { return first_turn_of(context, std::move(majors)); });
}

auto lettered(const Ruler_context& context, const rhino_graduation& graduation, std::vector<Major> majors, std::span<const Major> held) -> std::vector<Major> {
    const Rows& rows = context.reader.rows();

    std::optional<std::function<ON_wString(const Major&)>> prepared;
    const auto written = [&](const Major& major) {
        const auto& write = prepared ? *prepared : prepared.emplace(tick_writer_of(rows, graduation, document_of(context.view), format_space(context.view.get().serial)));
        return measure(std::array{Word{.text = write(major), .font = context.font, .tabular = true}}, rows, context.lettering, context.size, context.dpi);
    };
    std::ranges::for_each(majors, [&](Major& major) {
        const auto found = std::ranges::lower_bound(held, major.value, {}, &Major::value);
        const bool kept = found != held.end() && found->run && identical(found->value, major.value) && identical(found->index, major.index);
        major.run = kept ? found->run : std::optional{written(major)};
    });
    return majors;
}

auto rank_of(const Ruler_context& context, std::size_t index, std::span<const Major> held, double least, bool lettering) -> std::optional<Rank> {
    const rhino_graduation& graduation = slice(context.reader.rows().graduations, context.ruler.get().graduations)[index];
    return majors_of(context, graduation).transform([&](std::vector<Major> majors) {
        auto written = lettering ? lettered(context, graduation, std::move(majors), held) : std::move(majors);
        auto frames = frames_of(context, written | std::views::transform(&Major::value));
        const auto extent = [&](const Run& run) { return plate_of(run, context.lettering, context.dpi).Diagonal().x + context.lettering.get().gap * context.dpi; };
        const double spacing = std::ranges::fold_left(written | std::views::transform(&Major::run) | std::views::join | std::views::transform(extent), least, std::ranges::max);
        return Rank{.index = index, .majors = std::move(written), .frames = std::move(frames), .spacing = spacing};
    });
}

auto fits(const ON_4iRect& port, const Rank& rank) -> bool {
    return std::ranges::all_of(rank.frames | std::views::pairwise, [&](const auto& neighbors) {
        const auto& [left, right] = neighbors;
        return !inside(port, left) || !inside(port, right) || ON_2dPoint{left->screen}.DistanceToSquared(ON_2dPoint{right->screen}) >= rank.spacing * rank.spacing;
    });
}

auto ranking_of(const Ruler_context& context, std::span<const std::vector<Major>> graduations) -> Ranking {
    const ON_4iRect& port = context.view.get().port;
    const bool labeled = magic_enum::enum_flags_test(context.ruler.get().flags, rhino_ruler_flags_labels);
    const auto first_fitting = [&](std::size_t from, std::invocable<std::size_t> auto ranked) {
        return std::ranges::fold_left(std::views::iota(from, graduations.size()), Ranking{}, [&](Ranking held, std::size_t index) {
            std::optional<Rank> rank = held.fitted ? std::nullopt : std::invoke(ranked, index);
            const bool fitted = rank && fits(port, *rank);
            return !rank ? std::move(held) : fitted ? Ranking{.crowded = std::move(held.crowded), .fitted = std::move(rank)} : Ranking{.crowded = std::move(rank)};
        });
    };
    std::optional<Rank> ticks = first_fitting(0U, [&](std::size_t index) { return rank_of(context, index, {}, context.ruler.get().tick_spacing * context.dpi, false); }).fitted;
    Ranking labels =
        first_fitting(ticks ? ticks->index : graduations.size(), [&](std::size_t index) { return rank_of(context, index, graduations[index], context.ruler.get().spacing * context.dpi, labeled); });
    return Ranking{.crowded = labeled && labels.fitted ? std::move(labels.crowded) : std::nullopt, .fitted = std::move(labels.fitted), .ticks = std::move(ticks)};
}

// --- [TICKS]

auto ticks_on(const rhino_ruler& ruler, double side) noexcept -> bool { return magic_enum::enum_flags_test(ruler.flags, side < 0.0 ? rhino_ruler_flags_right : rhino_ruler_flags_left); }

auto reach_of(const View& view, const Ruler_frame& across, double side, double length) -> std::optional<ON_3dPoint> {
    const auto directional = [&] -> std::optional<ON_3dPoint> {
        const ON_3dVector direction = side * across.facing;
        const ON_4dPoint delta = view.device * ON_4dPoint{direction.x, direction.y, direction.z, 0.0};
        const ON_4dPoint from = view.device * ON_4dPoint{across.point};
        const double speed = screen_rate(view.device, across.point, across.screen, direction).Length() - length * delta.w / from.w;
        return speed > 0.0 ? valid(across.point + direction * (length / speed)) : std::nullopt;
    };
    return across.facing.IsZero() ? valid(view.local * (across.screen + (across.left * (side * length)))) : directional();
}

auto tick_end(const Ruler_context& context, const Ruler_frame& across, double side, double length) -> std::optional<ON_3dPoint> {
    const View& view = context.view;
    return reach_of(view, across, side, length).and_then([&](const ON_3dPoint& end) {
        const ON_Line line{across.point, end};
        const auto span = view.projection.clip.transform([&](const ON_Xform& clip) { return clip_interval(clip, line, context.clipping); }).value_or(std::optional{ON_Interval::ZeroToOne});
        return span.transform([&](const ON_Interval& kept) { return line.PointAt(kept.Max()); });
    });
}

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

auto ticks_of(const Ruler_context& context, const Ranking& ranking) -> std::vector<Tick> {
    const rhino_ruler& ruler = context.ruler;
    const std::span<const rhino_graduation> rungs = slice(context.reader.rows().graduations, ruler.graduations);
    const auto fixed = [major = ruler.major * context.dpi](double value, const std::optional<Ruler_frame>& across) { return Tick{.value = value, .length = major, .fixed = true, .across = across}; };
    const auto rung = [&](std::size_t index) { return rung_of(context.reader, ruler, rungs[index]); };
    const auto graded = [&](const Rank& finest) {
        const std::size_t coarsest = ranking.fitted.transform([](const Rank& rank) { return rank.index; }).value_or(rungs.size());
        const auto labelled = coarsest != finest.index && coarsest < rungs.size() ? std::optional{rung(coarsest)} : std::nullopt;
        const auto between = std::views::iota(finest.index + 1U, std::max(finest.index + 1U, coarsest)) | std::views::transform(rung) | std::ranges::to<std::vector>();
        return std::views::zip_transform(
                   [&](const Major& major, const std::optional<Ruler_frame>& across) {
                       const auto on = [&major](const auto& matches) { return matches(major.value).has_value(); };
                       return coarsest == finest.index || std::ranges::any_of(labelled, on)
                                  ? fixed(major.value, across)
                                  : Tick{.value = major.value, .length = (std::ranges::any_of(between, on) ? ruler.medium : ruler.minor) * context.dpi, .across = across};
                   },
                   finest.majors,
                   finest.frames)
               | std::ranges::to<std::vector>();
    };
    const std::array ends{context.drawn[0], context.drawn[1]};
    const std::span<const double> closed = std::span{ends}.first(context.drawn.IsInterval() && !magic_enum::enum_flags_test(ruler.flags, rhino_ruler_flags_open) ? ends.size() : 0UZ);
    std::vector<Tick> ticks = ranking.ticks.transform(graded).value_or(std::vector<Tick>{});
    ticks.append_range(std::views::zip_transform(fixed, closed, frames_of(context, closed)) | std::views::filter([&context](const Tick& tick) { return context.visible.Includes(tick.value); }));
    return first_turn_of(context, std::move(ticks))
           | std::views::chunk_by([](const Tick& left, const Tick& right) static { return equal(left.value, right.value); })
           | std::views::transform([](const auto& same) { return *std::ranges::max_element(same, {}, &Tick::fixed); })
           | std::ranges::to<std::vector>();
}

auto rule_ticks(const Ruler_context& context, const Ranking& ranking, Marks& marks) -> void {
    const rhino_ruler& ruler = context.ruler;
    const auto along_drawn = [&](double value) {
        return context.track.get().fraction_of(value).transform([&](double fraction) { return context.fractions.ClampedNormalizedParameterAt(fraction); }).value_or(0.0);
    };
    const std::vector<Tick> ticks = ticks_of(context, ranking);
    const auto edge = [&](const Tick& tick, const Ruler_frame& at, double side) {
        return ticks_on(ruler, side) ? tick_end(context, at, side, length_of(context, at, tick.length)).value_or(at.point) : at.point;
    };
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
            const auto clipped = [&](const ON_Line& line) {
                return viewport_span(context.view, line, context.clipping).and_then([&](const ON_Interval& span) { return valid(ON_Line{line.PointAt(span.Min()), line.PointAt(span.Max())}); });
            };
            const auto line_on = [&](double side) {
                return grid ? clipped(ON_Line{crossing.point + ruler.across.t0 * crossing.facing, crossing.point + ruler.across.t1 * crossing.facing})
                            : tick_end(context, crossing, side, length_of(context, crossing, tick.length)).and_then([&](const ON_3dPoint& end) { return clipped(ON_Line{crossing.point, end}); });
            };
            auto lines = sides | std::views::filter([&](double side) { return grid ? side > 0.0 : ticks_on(ruler, side); }) | std::views::transform(line_on) | std::views::join;
            const std::size_t before = marks.lines.size();
            std::ranges::for_each(lines, [&](const ON_Line& line) {
                marks.lines.push_back(line);
                marks.line_positions.push_back(along);
                marks.major.push_back(tick.fixed);
            });
            marks.stations.append_range(marks.lines.size() != before ? std::optional{Ruler_station{.value = tick.value, .major = tick.fixed}} : std::nullopt);
        });
    });
}

}

auto rung_of(const Reader& reader, const rhino_ruler& ruler, const rhino_graduation& graduation) -> std::function<std::optional<double>(double)> {
    return [marks = slice(reader.rows().scalars, graduation.marks) | std::views::transform([&reader](const rhino_scalar& mark) { return evaluate(reader, mark); }) | std::ranges::to<std::vector>(),
               step = graduation.step,
               start = track_of(reader, ruler.rail).and_then([](const Track& track) { return track.station_at(0.0); })](double value) {
        const auto marked = [&] {
            const auto found = std::ranges::find_if(marks, [value](double mark) { return equal(mark, value); });
            return found == marks.end() ? std::nullopt : std::optional{static_cast<double>(found - marks.begin())};
        };
        const auto regular = [&] {
            const double nearest = step * std::round(value / step);
            return equal(value, nearest) ? start.transform([&](double origin) { return std::round((nearest - origin) / step); }) : std::nullopt;
        };
        return marks.empty() ? regular() : marked();
    };
}

// --- [LABELS]

namespace {

auto label_side_of(const rhino_ruler& ruler) noexcept -> double { return ticks_on(ruler, -1.0) && !ticks_on(ruler, 1.0) ? 1.0 : -1.0; }

auto label_direction_of(const rhino_ruler& ruler, const View& view, const Ruler_frame& across) -> ON_2dVector {
    const double side = label_side_of(ruler);
    const ON_2dVector flat = across.left * side;
    ON_2dVector toward = screen_rate(view.device, across.point, across.screen, across.facing * side);
    return toward.Unitize() ? toward : flat;
}

auto outward_of(const Ruler_frame& across, const ON_2dVector& direction) -> ON_2dVector { return across.left * std::copysign(1.0, across.left * direction); }

auto mark_of(const Ruler_context& context, const Rank& rank, std::size_t major, double fade, const Ruler_frame& across) -> Mark {
    const Run& run = *rank.majors[major].run;
    const rhino_ruler& ruler = context.ruler;
    const rhino_style& lettering = context.lettering;
    const View& view = context.view;
    const double side = label_side_of(ruler);
    const double tick = ticks_on(ruler, side) ? tick_end(context, across, side, length_of(context, across, ruler.major * context.dpi))
                                                    .and_then([&](const ON_3dPoint& end) { return projected(view.device, end); })
                                                    .transform([&across](const ON_3dPoint& end) { return ON_2dPoint{end}.DistanceTo(across.screen); })
                                                    .value_or(0.0)
                                              : 0.0;
    const ON_2dVector normal = label_direction_of(ruler, view, across);
    const bool rotated = magic_enum::enum_flags_test(ruler.flags, rhino_ruler_flags_aligned_labels) && across.aligned;
    const double angle = rotated ? std::remainder(std::atan2(-across.along.y, across.along.x), std::numbers::pi) : 0.0;
    const ON_BoundingBox plate = plate_of(run, lettering, context.dpi);
    const ON_2dVector horizontal{shifted(ON_2dPoint::Origin, angle, ON_2dVector::XAxis)};
    const ON_2dVector vertical{shifted(ON_2dPoint::Origin, angle, ON_2dVector::YAxis)};
    const ON_3dVector support{horizontal * normal, vertical * normal, 0.0};
    const double extent = ON_PlaneEquation::CreateFromPointAndNormal(plate.Center(), support).MaximumValueAt(plate);
    const ON_2dPoint on{across.screen};
    const Anchor anchor = anchor_of(run, shifted(on + (normal * (tick + (lettering.gap * context.dpi) + extent)), angle, -ON_2dVector{plate.Center()}), angle, lettering, context.dpi);
    return Mark{
        .anchor = anchor, .reach = ON_PlaneEquation::CreateFromPointAndNormal(on, outward_of(across, normal)).MaximumValueAt(anchor.box), .fade = fade, .graduation = rank.index, .major = major
    };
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

// --- [MARKS]

auto rule(const Reader& reader, const rhino_ruler& ruler, const View& view, const Marks_key& key, Primitive_cache& built) -> void {
    const ON_Interval drawn{evaluate(reader, ruler.drawn_from), evaluate(reader, ruler.drawn_to)};
    const auto sighted = track_of(reader, ruler.rail).and_then([&](const Track& track) {
        return fractions_of(track, drawn).and_then([&](const ON_Interval& fractions) {
            const auto visible = drawn.IsSingleton()     ? std::optional{Sight{.range = drawn, .length = 0.0}}
                                 : built.strokes.empty() ? std::nullopt
                                                         : sight_of(track, *built.strokes.front().curve, drawn, fractions, view, key.sections);
            return visible.transform([&](const Sight& sight) {
                return Ruler_context{
                    .reader = reader,
                    .track = track,
                    .view = view,
                    .ruler = ruler,
                    .lettering = style_of(reader, ruler.label_style),
                    .clipping = key.sections,
                    .drawn = drawn,
                    .fractions = fractions,
                    .visible = sight.range,
                    .size = key.majors.sizes.front(),
                    .length = sight.length,
                    .dpi = key.majors.sizes.back(),
                    .font = key.majors.font
                };
            });
        });
    });
    Marks& marks = built.marks;
    marks.cells.clear();
    marks.lines.clear();
    marks.line_positions.clear();
    marks.major.clear();
    marks.labels.clear();
    marks.tick_graduation.reset();
    marks.stations.clear();
    std::ranges::for_each(sighted, [&](const Ruler_context& context) {
        auto& graduations = current(marks.majors, key.majors, [&ruler](const Majors_key&) { return std::vector<std::vector<Major>>(ruler.graduations.count); }).graduations;
        Ranking ranking = ranking_of(context, graduations);
        rule_ticks(context, ranking, marks);
        marks.tick_graduation = marks.stations.empty() ? std::nullopt : ranking.ticks.transform([](const Rank& rank) { return rank.index; });
        const std::span<Rank> fitted{ranking.fitted};
        std::ranges::for_each(fitted.first(magic_enum::enum_flags_test(ruler.flags, rhino_ruler_flags_labels) ? fitted.size() : 0UZ), [&](Rank& rank) {
            rule_labels(context, rank, {}, marks);
            std::ranges::for_each(ranking.crowded, [&](Rank& finer) {
                rule_labels(context, finer, rank.majors, marks);
                graduations[finer.index] = std::move(finer.majors);
            });
            graduations[rank.index] = std::move(rank.majors);
        });
    });
}

}

auto marks_of(const Reader& reader [[clang::lifetimebound]], std::uint32_t primitive, const View& view, const CRhinoDisplayPipeline& pipeline) -> const Marks& {
    const auto ruler = as<rhino_ruler>(reader.rows().primitives[primitive]);
    const Clock::time_point now = reader.evaluation().frame.transform(&Frame::at).value_or(reader.evaluation().at);
    const Look look = look_with(reader, ruler->label_style, reader.placement().state, now);
    const View placed = view_in(view, pipeline.ModelTransform());
    const ON_Xform inverse = pipeline.ModelTransform().Inverse();
    const auto stages = passes_of(pipeline.DepthMode() == DM_ALWAYS_IN_FRONT, style_of(reader, reader.row().style));
    const auto planes = std::ranges::contains(stages, Occlusion::front) ? ON_SimpleArray<ON_PlaneEquation>{} : clip_planes(pipeline, inverse);
    Primitive_cache& built = reader.cache(primitive);
    const Marks_key key{
        .ruler = built.key,
        .majors = {.lettering = lettering_of(reader), .sizes = {look.font_size, reader.evaluation().dpi}, .primitive = primitive, .font = font_of(look.row, reader.placement().state)},
        .pointer = ruler->reach > 0.0 ? reader.pointer() : std::nullopt,
        .device = placed.device,
        .port = view.port,
        .sections = planes | std::ranges::to<std::vector>()
    };
    const auto remarked = [&] -> const Marks& {
        rule(reader, *ruler, placed, key, built);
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
            auto segments = built.marks.lines | std::views::transform([&placed](const ON_Line& tick) { return screen_line(placed.device, tick, placed.projection.clip); }) | std::views::join;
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
