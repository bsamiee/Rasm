#import <AppKit/NSEvent.h>
#import <AppKit/NSHapticFeedback.h>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <functional>
#include <iterator>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/interactive/gestures/constraints.hpp"
#include "rhino/interactive/gestures/pointers.hpp"
#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/gestures/transforms.hpp"
#include "rhino/interactive/lists/formats.h"
#include "rhino/interactive/lists/motions.h"
#include "rhino/interactive/lists/parts.h"
#include "rhino/interactive/lists/pools.h"
#include "rhino/interactive/lists/primitives.h"
#include "rhino/interactive/lists/rulers.h"
#include "rhino/interactive/lists/scalars.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::interactive::gestures {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Resolution {
    std::span<double> currents;
    std::span<double> requested;
    std::span<double> resolved;
};

struct Outcome {
    std::optional<Capture> capture{};
    bool clamped{};
};

struct Resolving {
    Outcome outcome;
    std::span<double> values;
};

struct Feedback {
    bool aligned{};
    bool stepped{};
};

struct Asked {
    std::span<const std::uint32_t> components;
    std::span<const rasm_rhino_range> frames;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

auto currents_of(const Holding& held, std::span<double> currents) -> void {
    std::ranges::copy(held.drag->initials, currents.begin());
    std::ranges::for_each(held.lowering.components(), [&](std::uint32_t component) { currents[component] = held.list->values[component].current; });
}

auto resolution_of(Holding& held) -> Resolution {
    const std::span<double> workspace = held.drag->workspace;
    const std::size_t count = held.drag->initials.size();
    const Resolution resolution{.currents = workspace.first(count), .requested = workspace.subspan(count, count), .resolved = workspace.last(count)};
    currents_of(held, resolution.currents);
    std::ranges::copy(resolution.currents, resolution.requested.begin());
    std::ranges::copy(resolution.currents, resolution.resolved.begin());
    return resolution;
}

// --- [VIEWS]

auto evaluation_at(scene::List& list, const CRhinoViewport& viewport, scene::Clock::time_point now) -> std::expected<std::reference_wrapper<scene::Evaluation>, values::Rhino_error> {
    return values::require(list.evaluation(viewport.RuntimeSerialNumber()).has_value(), values::Rhino_error::declined)
        .and_then([&viewport] { return values::present(viewport.DisplayPipeline(), values::Rhino_error::declined); })
        .transform([&list, now](CRhinoDisplayPipeline& pipeline) { return std::ref(scene::evaluation_of(list, pipeline, now)); });
}

// --- [LIMITS]

auto limit_of(const scene::Reader& reader, const Drag& drag, std::uint32_t component) -> ON_Interval {
    const scene::Rows& rows = reader.rows();
    const std::span<const rasm_rhino_scalar> limits = scene::drag_slice(rows, drag.part, rows.scalars, &rasm_rhino_drag::limits);
    const auto found = std::ranges::find(drag.order, component);
    const auto pair = 2U * static_cast<std::size_t>(std::ranges::distance(drag.order.begin(), found));
    return found != drag.order.end() && pair < limits.size() ? ON_Interval{evaluate(reader, limits[pair]), evaluate(reader, limits[pair + 1U])}
                                                             : std::bit_cast<ON_Interval>(rows.components[component].range);
}

auto steps_of(const rasm_rhino_component& component, double increment, double value) -> std::optional<double> {
    const bool logarithmic = magic_enum::enum_flags_test(component.flags, rasm_rhino_component_flags_logarithmic);
    const double origin = component.origin;
    const auto measured = [&] {
        const double base = std::fabs(origin);
        const double at = std::fabs(value);
        const double delta = at - base;
        const double distance = std::fabs(delta) <= base * 0.5 ? std::log1p(delta / base) : std::log(at) - std::log(base);
        return distance / std::log(increment);
    };
    const auto steps = [&] {
        const double delta = value - origin;
        const double count = logarithmic ? measured() : (std::isfinite(delta) ? delta / increment : value / increment - origin / increment);
        return std::isfinite(count) ? std::optional{count} : std::nullopt;
    };
    const bool usable =
        std::isfinite(increment) && (logarithmic ? increment > 1.0 && std::fabs(origin) > 0.0 && std::fabs(value) > 0.0 && std::signbit(origin) == std::signbit(value) : increment > 0.0);
    return usable ? steps() : std::nullopt;
}

auto round_to(const rasm_rhino_component& component, double increment, double value, double steps) -> double {
    return steps_of(component, increment, value)
        .transform([&component, increment, steps, value](double held) {
            const double count = std::round(held + steps);
            const auto logarithmic = [&] {
                const double factor = std::pow(increment, count);
                return std::isnormal(factor) ? component.origin * factor : std::copysign(std::exp(std::fma(count, std::log(increment), std::log(std::fabs(component.origin)))), component.origin);
            };
            const double placed = magic_enum::enum_flags_test(component.flags, rasm_rhino_component_flags_logarithmic) ? logarithmic() : std::fma(count, increment, component.origin);
            return std::isnan(placed) ? value : placed;
        })
        .value_or(value);
}

// --- [MAGNETS]

auto ruler_label(const scene::Reader& reader, const rasm_rhino_ruler& ruler, double value, std::optional<const CRhinoDoc&> document) -> std::optional<ON_wString> {
    const scene::Rows& rows = reader.rows();
    const auto index_of = [&](const rasm_rhino_graduation& graduation) -> std::optional<double> {
        const std::span<const rasm_rhino_scalar> marks = scene::slice(rows.scalars, graduation.marks);
        const auto marked = [&] -> std::optional<double> {
            const auto found = std::ranges::find_if(marks, [&](const rasm_rhino_scalar& mark) { return scene::equal(evaluate(reader, mark), value); });
            return found == marks.end() ? std::nullopt : std::optional{static_cast<double>(found - marks.begin())};
        };
        const auto tick = [&] { return std::round((value - evaluate(reader, rows.rails[ruler.rail].from)) / graduation.step); };
        return marks.empty() ? (scene::equal(value, value - std::remainder(value, graduation.step)) ? std::optional{tick()} : std::nullopt) : marked();
    };
    const auto label = [&](const rasm_rhino_graduation& graduation) {
        return index_of(graduation).transform([&](double index) { return scene::tick_writer_of(rows, graduation, document)({.value = value, .index = index}); });
    };
    auto labels = scene::slice(rows.graduations, ruler.graduations) | std::views::reverse | std::views::transform(label) | std::views::join;
    const auto match = labels.begin();
    return match == labels.end() ? std::nullopt : std::optional{*match};
}

auto name_of(const scene::Reader& reader, const Magnet& magnet, std::optional<const CRhinoDoc&> document) -> ON_wString {
    const scene::Rows& rows = reader.rows();
    const auto labelled = magnet.ruler.and_then(
        [&](std::uint32_t primitive) { return ruler_label(reader.at(rows.owners[primitive]), *scene::as<rasm_rhino_ruler>(rows.primitives[primitive]), magnet.value, document); });
    return labelled ? *labelled : scene::format(rows, rows.formats[rows.components[magnet.component].format], magnet.value, document);
}

auto gather(
    std::vector<Candidate>& candidates, const scene::Reader& reader, std::uint32_t component, std::span<const std::uint32_t> members, const ON_Interval& limit, const ON_2dPoint& at, double radius)
    -> void {
    const scene::Rows& rows = reader.rows();
    const ON_Xform& gauge = gauge_of(reader);
    const auto within = std::views::filter([&limit](const Candidate& candidate) { return limit.Includes(candidate.value); });
    const auto reached = [&](const Located_ruler& ruler) {
        const ON_Xform placed = gauge * reader.at(rows.owners[ruler.primitive]).placement().frame.sized;
        return magic_enum::enum_flags_test(ruler.row.get().flags, rasm_rhino_ruler_flags_snaps) && std::ranges::any_of(reader.cache(ruler.primitive).marks.lines, [&](const ON_Line& line) {
            return ON_Line{ON_2dPoint{placed * line.from}, ON_2dPoint{placed * line.to}}.MinimumDistanceTo(at) <= radius;
        });
    };
    const auto moves = [component, members](const rasm_rhino_operation& operation) {
        return (operation.kind == rasm_rhino_operation_kind_component || operation.kind == rasm_rhino_operation_kind_requested)
               && (operation.component == component || std::ranges::contains(members, operation.component));
    };
    const auto rests = [&](const rasm_rhino_scalar& snap) { return std::ranges::none_of(scene::slice(rows.operations, snap.program), moves); };
    candidates.assign_range(scene::drag_slice(rows, reader.part(), rows.scalars, &rasm_rhino_drag::snaps) | std::views::filter(rests) | std::views::transform([&reader](const rasm_rhino_scalar& snap) {
        return Candidate{.value = evaluate(reader, snap)};
    }) | within);
    candidates.append_range(rest_of(reader.list(), component) | std::views::transform([](double rest) { return Candidate{.value = rest}; }) | within);
    candidates.append_range(rulers_of(rows, reader.part(), component) | std::views::filter(reached) | std::views::transform([&reader](const Located_ruler& ruler) {
        return reader.cache(ruler.primitive).marks.values | std::views::transform([ruler](double value) { return Candidate{.value = value, .ruler = ruler}; });
    }) | std::views::join | within);
}

auto digest_of(std::ranges::input_range auto&& values) -> std::uint64_t {
    return std::ranges::fold_left(values, std::uint64_t{}, [](std::uint64_t digest, double value) static { return scene::mixed(digest, std::bit_cast<std::uint64_t>(value)); });
}

auto attract(const scene::Reader& reader, const scene::Reader& base, Drag& drag, std::uint32_t component, std::span<const std::uint32_t> members, std::span<double> trial, const ON_Interval& limit)
    -> std::optional<Magnet> {
    const ON_Xform& gauge = gauge_of(reader);
    const double pickbox_radius = style_of(reader, reader.row().style).pickbox_radius;
    gather(drag.candidates, reader, component, members, limit, ON_2dPoint{gauge * drag.sampled}, pickbox_radius);
    const auto nearest = [&] -> std::optional<Magnet> {
        const std::span<const rasm_rhino_motion> motions = scene::slice(base.rows().motions, base.row().motions);
        const auto moves = [component](const rasm_rhino_motion& motion) { return scene::contains(motion.components, component); };
        const auto first = static_cast<std::size_t>(std::ranges::distance(motions.begin(), std::ranges::find_if(motions, moves)));
        const auto last = static_cast<std::size_t>(std::ranges::distance(std::ranges::find_if(motions | std::views::reverse, moves), motions.rend()));
        const std::span<const rasm_rhino_motion> varied = motions.subspan(first, std::max(first, last) - first);
        const ON_Xform before = gauge * placement_of(base, motions.first(first), trial);
        const ON_3dPoint after = placement_of(base, motions.subspan(first + varied.size()), trial) * (drag.inverse * drag.start);
        const double asked = trial[component];
        const auto seen = [&](double value) {
            trial[component] = value;
            return ON_2dPoint{before * (placement_of(base, varied, trial) * after)};
        };
        const ON_2dPoint origin = seen(asked);
        trial[component] = 0.0;
        const Anchor_key key{
            .before = before,
            .after = after,
            .held = digest_of(varied | std::views::transform([trial](const rasm_rhino_motion& motion) { return scene::slice(trial, motion.components); }) | std::views::join),
            .candidates = digest_of(drag.candidates | std::views::transform(&Candidate::value))
        };
        const Anchors& anchors = scene::current(
            drag.anchors, key, [&](const Anchor_key&) { return drag.candidates | std::views::transform(&Candidate::value) | std::views::transform(seen) | std::ranges::to<std::vector>(); });
        trial[component] = asked;
        const auto distances = anchors.points | std::views::transform([&origin](const ON_2dPoint& point) { return std::fmin(point.DistanceTo(origin), ON_DBL_MAX); });
        const auto found = std::ranges::min_element(distances);
        const Candidate& pull = drag.candidates[static_cast<std::size_t>(found - distances.begin())];
        return *found > pickbox_radius
                   ? std::nullopt
                   : std::optional{
                         Magnet{.rows = reader.list().rows, .ruler = pull.ruler.transform([](const Located_ruler& ruler) { return ruler.primitive; }), .component = component, .value = pull.value}
                     };
    };
    return drag.candidates.empty() ? std::nullopt : nearest();
}

// --- [RESOLUTION]

auto members_of(const scene::Reader& reader, const Holding& held) -> std::vector<std::uint32_t> {
    return held.drag->joins
           | std::views::filter([&](const rasm_rhino_join& join) { return held.lowering.components().count(join.component) == 1 && scene::equal(evaluate(reader, join.when), 1.0); })
           | std::views::transform(&rasm_rhino_join::component)
           | std::ranges::to<std::vector>();
}

auto join(const scene::Reader& reader, const Drag& drag, std::span<const std::uint32_t> members, std::uint32_t primary, const Resolution& resolution, Outcome outcome) -> Outcome {
    const auto shared = [&] {
        const auto travel_of = [&drag](const ON_Interval& range, std::uint32_t component) { return ON_Interval{range.Min() - drag.initials[component], range.Max() - drag.initials[component]}; };
        const std::optional<ON_Interval> window =
            std::ranges::fold_left(members, std::optional{travel_of(limit_of(reader, drag, primary), primary)}, [&](std::optional<ON_Interval> open, std::uint32_t component) {
                return open.and_then([&](ON_Interval range) {
                    return range.Intersection(travel_of(std::bit_cast<ON_Interval>(reader.rows().components[component].range), component)) ? std::optional{range} : std::nullopt;
                });
            });
        const double asked = resolution.resolved[primary] - drag.initials[primary];
        const double delta = window ? std::clamp(asked, window->Min(), window->Max()) : 0.0;
        const bool clamped = !window || !window->Includes(asked);
        resolution.resolved[primary] = clamped ? drag.initials[primary] + delta : resolution.resolved[primary];
        std::ranges::for_each(members, [&](std::uint32_t component) { resolution.resolved[component] = drag.initials[component] + delta; });
        return Outcome{.capture = std::move(outcome.capture), .clamped = outcome.clamped || clamped};
    };
    return members.empty() ? std::move(outcome) : shared();
}

// --- [FEEDBACK]

auto crosses_step(const scene::Rows& rows, std::uint32_t component, double from, double to) -> bool {
    const rasm_rhino_component& row = rows.components[component];
    const rasm_rhino_format& format = rows.formats[row.format];
    const auto step = [&row](double value) { return std::round(steps_of(row, row.increment, value).value_or(value)); };
    return (format.kind == rasm_rhino_format_kind_item || (format.kind == rasm_rhino_format_kind_number && format.digits == 0)) && std::islessgreater(step(from), step(to));
}

auto feel(const Feedback& feedback) -> void {
    const std::array patterns{std::pair{feedback.aligned, NSHapticFeedbackPatternAlignment}, std::pair{feedback.stepped, NSHapticFeedbackPatternLevelChange}};
    std::ranges::for_each(patterns | std::views::filter(&std::pair<bool, NSHapticFeedbackPattern>::first) | std::views::values,
        [](NSHapticFeedbackPattern pattern) { [NSHapticFeedbackManager.defaultPerformer performFeedbackPattern:pattern performanceTime:NSHapticFeedbackPerformanceTimeDefault]; });
}

// --- [APPLYING]

auto apply_resolution(Holding& held, std::uint32_t primary, const Resolution& resolution, Outcome outcome, scene::Clock::time_point now) -> void {
    Drag& drag = *held.drag;
    scene::List& list = *held.list;
    const scene::Rows& rows = *list.rows;
    std::ranges::for_each(held.increments.keys() | std::views::filter([&rows](std::uint32_t written) { return !scene::is_locked(rows, written); }), [&](std::uint32_t component) {
        const bool asked = component == primary || std::ranges::contains(drag.order, component);
        scene::track(list, component, resolution.resolved[component], asked ? resolution.requested[component] : resolution.resolved[component]);
    });
    feel(
        {.aligned = outcome.capture && (!drag.capture || drag.capture->name != outcome.capture->name),
            .stepped = (outcome.clamped && !drag.clamped) || std::ranges::any_of(held.increments.keys(), [&](std::uint32_t component) {
                return crosses_step(rows, component, resolution.currents[component], resolution.resolved[component]);
            })});
    drag.capture = std::move(outcome.capture);
    drag.clamped = outcome.clamped;
    held.lowering.mark(now);
}

auto follow_motion(scene::Evaluation& evaluation, Holding& held, const Pointer& pointer, std::optional<const CRhinoViewport&> viewport, std::optional<ON_Xform> from_start = std::nullopt) -> void {
    Drag& drag = *held.drag;
    const scene::List& list = *held.list;
    const scene::Rows& rows = *list.rows;
    const scene::Reader reader{list, evaluation, drag.part};
    const scene::Reader base{drag.base.snapshot, drag.base.evaluation, drag.part};
    const std::span<const rasm_rhino_motion> motions = scene::drag_slice(rows, drag.part, rows.motions, &rasm_rhino_drag::motions);
    const auto rolling = [&](const ON_3dPoint& place) {
        const ON_3dPoint pixel = evaluation.screen * place;
        return viewport->MouseTrackballVector(static_cast<int>(std::lround(pixel.x * evaluation.dpi)), static_cast<int>(std::lround(pixel.y * evaluation.dpi)));
    };
    const bool rolls = viewport && std::ranges::any_of(motions, [](const rasm_rhino_motion& motion) { return motion.kind == rasm_rhino_motion_kind_rotate && std::popcount(motion.axes) > 1; });
    const auto trackball = rolls ? std::optional{std::array{rolling(drag.sampled), rolling(pointer.point)}} : std::nullopt;
    const bool geared = !from_start && reader.row().frame_kind == rasm_rhino_frame_kind_facing;
    drag.geared = geared ? drag.geared + ((pointer.point - drag.sampled) * gear_of(pointer.modifiers)) : pointer.point;
    drag.sampled = pointer.point;
    const Resolution resolution = resolution_of(held);
    const std::span<double> requested = resolution.requested;
    const std::span<double> resolved = resolution.resolved;
    const auto typed = [&](double value) {
        requested[drag.primary] = value;
        return Asked{.components = std::span{&drag.primary, 1U}, .frames = {}};
    };
    const auto solved = [&] {
        invert(base,
            drag,
            Sample{
                .ray = pointer.ray,
                .trackball = trackball,
                .transform = from_start,
                .constrained = pointer.snap.has_value() || drag.settings.constraint.visit(values::Overloaded{[](std::monostate) { return false; }, [](const auto&) { return true; }}),
                .snapped = pointer.snap.has_value() || from_start.has_value()
            },
            resolution.currents,
            requested,
            held.increments);
        return Asked{.components = drag.order, .frames = drag.frames};
    };
    const Asked asked = pointer.typed ? typed(*pointer.typed) : solved();
    const std::vector<std::uint32_t> members = members_of(reader, held);
    const auto in_frame = [&](std::uint32_t component) { return std::ranges::any_of(drag.frames, [component](rasm_rhino_range frame) { return scene::contains(frame, component); }); };
    const bool exact = pointer.typed || pointer.snap || from_start;
    const Resolving freed = std::ranges::fold_left(asked.components | std::views::filter(std::not_fn(in_frame)),
        Resolving{
            .outcome = {.capture = pointer.snap.transform([](const Snap_mark& mark) { return Capture{.at = mark.point, .name = ON_wString{RhinoApp().OsnapName(mark.mode)}}; })}, .values = resolved
        },
        [&](Resolving prior, std::uint32_t component) {
            const std::span<double> values = prior.values;
            const ON_Interval limit = limit_of(reader, drag, component);
            const double inside = std::clamp(requested[component], limit.Min(), limit.Max());
            values[component] = inside;
            const auto pulled = exact ? std::nullopt : attract(reader, base, drag, component, members, values, limit);
            values[component] = exact    ? inside
                                : pulled ? pulled->value
                                         : std::clamp(round_to(rows.components[component], held.increments.find(component)->second, inside, 0.0), limit.Min(), limit.Max());
            const auto captured = [&](const Magnet& magnet) {
                const auto kept = drag.capture.and_then([&magnet](const Capture& last) { return last.magnet == magnet ? std::optional{last.name} : std::nullopt; });
                const auto name = [&] { return name_of(reader, magnet, values::borrowed<const CRhinoDoc>(CRhinoDoc::FromRuntimeSerialNumber(held.document))); };
                return Capture{.at = placement_of(base, scene::slice(base.rows().motions, base.row().motions), values) * (drag.inverse * drag.start), .name = kept ? *kept : name(), .magnet = magnet};
            };
            return Resolving{
                .outcome =
                    {.capture = pulled.transform(captured).or_else([&prior] { return std::move(prior.outcome.capture); }), .clamped = prior.outcome.clamped || !limit.Includes(requested[component])},
                .values = values
            };
        });
    const Resolving framed = std::ranges::fold_left(asked.frames, freed, [&](Resolving prior, rasm_rhino_range frame) {
        const bool allowed = std::ranges::all_of(scene::indices_of(frame), [&](std::uint32_t component) { return limit_of(reader, drag, component).Includes(requested[component]); });
        std::ranges::copy(scene::slice(allowed ? requested : resolution.currents, frame), scene::slice(prior.values, frame).begin());
        return Resolving{.outcome = {.capture = std::move(prior.outcome.capture), .clamped = prior.outcome.clamped || !allowed}, .values = prior.values};
    });
    auto pressable = scene::indices_of(scene::drag_of(rows, drag.part)->pressure) | std::views::filter([&rows](std::uint32_t component) { return !scene::is_locked(rows, component); });
    std::ranges::for_each(pressable, [&](std::uint32_t component) {
        const auto pressed = pointer.pressure.and_then([&](double force) { return scene::scale_of(rows.components[component]).value_at(std::clamp(force, 0.0, 1.0)); });
        resolved[component] = pressed.value_or(resolved[component]);
        requested[component] = pressed.value_or(requested[component]);
    });
    apply_resolution(held, drag.primary, resolution, join(reader, drag, members, drag.primary, resolution, framed.outcome), pointer.at);
}

auto assign_joined(Holding& held, std::uint32_t component, double value, scene::Clock::time_point now) -> void {
    const scene::Reader reader{*held.list, scene::viewless(*held.list, now), held.drag->part};
    const ON_Interval limit = limit_of(reader, *held.drag, component);
    const Resolution resolution = resolution_of(held);
    resolution.requested[component] = value;
    resolution.resolved[component] = std::clamp(value, limit.Min(), limit.Max());
    apply_resolution(held, component, resolution, join(reader, *held.drag, members_of(reader, held), component, resolution, Outcome{.clamped = !limit.Includes(value)}), now);
}

auto assign_alone(Holding& held, std::uint32_t component, double value, scene::Clock::time_point now) -> void {
    scene::List& list = *held.list;
    const auto range = std::bit_cast<ON_Interval>(list.rows->components[component].range);
    const double inside = std::clamp(value, range.Min(), range.Max());
    feel({.stepped = !range.Includes(value) || crosses_step(*list.rows, component, list.values[component].current, inside)});
    scene::track(list, component, inside, value);
    held.lowering.mark(now);
}

// --- [PRESSING]

auto writes_of(const scene::Rows& rows, std::uint32_t part) -> std::expected<std::vector<std::uint32_t>, values::Rhino_error> {
    const rasm_rhino_part& row = rows.parts[part];
    std::vector<std::uint32_t> writes;
    std::ranges::set_union(rows.facts[part].writes, scene::indices_of(row.step), std::back_inserter(writes));
    const bool enabled = !magic_enum::enum_flags_test(row.flags, rasm_rhino_part_flags_disabled) && !magic_enum::enum_flags_test(rows.presence, rasm_rhino_presence_flags_disabled);
    return values::require(enabled && !std::ranges::all_of(writes, std::bind_front(scene::is_locked, std::cref(rows))), values::Rhino_error::declined).transform([&writes] {
        return std::move(writes);
    });
}

auto frame_of(const scene::Reader& reader, const rasm_rhino_motion& motion) -> Frame {
    const auto held = [&] { return scene::plane_at([&](std::size_t index) { return reader.list().values[motion.components.first + index].current; }); };
    const ON_Plane plane = scene::moves_plane(motion) ? held() : frame_at(reader, motion.plane, motion.origin);
    Frame frame{.plane = plane, .directions = {plane.xaxis, plane.yaxis, plane.zaxis}, .slots = {}, .count = static_cast<std::size_t>(std::popcount(motion.axes))};
    std::ranges::copy(std::views::indices(frame.slots.size()) | std::views::filter([axes = motion.axes](std::size_t axis) { return (axes & (1U << axis)) != 0U; }), frame.slots.begin());
    return frame;
}

auto start_of(const scene::Reader& reader, const rasm_rhino_motion& motion, std::span<const double> initials) -> Motion_start {
    const bool slides = motion.kind == rasm_rhino_motion_kind_along;
    auto rail = slides ? rail_of(reader, reader.rows().rails[motion.rail]) : nullptr;
    double length{};
    const bool measured = rail && magic_enum::enum_flags_test(reader.rows().rails[motion.rail].flags, rasm_rhino_rail_flags_by_length) && rail->GetLength(&length) && std::isnormal(length);
    return {
        .frame = frame_of(reader, motion),
        .inverse = motion_of(reader, motion, scene::slice(initials, motion.components)).Inverse(),
        .rail = std::move(rail),
        .length = measured ? std::optional{length} : std::nullopt
    };
}

auto press_at(const std::shared_ptr<scene::List>& list, std::uint32_t part, const Pointer& pointer, std::uint32_t document, std::invocable auto evaluate_at)
    -> std::expected<Hold, values::Rhino_error> {
    scene::List& target = *list;
    const scene::Rows& rows = *target.rows;
    const auto acquire = [&](const std::vector<std::uint32_t>& writes, scene::Evaluation& evaluation) {
        const scene::Reader reader{target, evaluation, part};
        const std::span<const rasm_rhino_motion> motions = scene::drag_slice(rows, part, rows.motions, &rasm_rhino_drag::motions);
        std::vector<double> initials = scene::values_of(target, &scene::Value::current);
        std::vector<rasm_rhino_motion> outer = outer_of(reader);
        std::vector<Motion_start> starts = motions | std::views::transform([&](const rasm_rhino_motion& motion) { return start_of(reader, motion, initials); }) | std::ranges::to<std::vector>();
        return settings_of(reader, starts, placement_of(reader, outer, initials), pointer.point, document).transform([&](Settings settings) {
            std::flat_map<std::uint32_t, double> increments{
                std::sorted_unique, writes, writes | std::views::transform([&reader](std::uint32_t component) { return increment_of(reader, component); }) | std::ranges::to<std::vector>()
            };
            std::vector<std::uint32_t> order =
                motions | std::views::transform([](const rasm_rhino_motion& motion) { return scene::indices_of(motion.components); }) | std::views::join | std::ranges::to<std::vector>();
            const rasm_rhino_range step = reader.row().step;
            const std::uint32_t primary = step.count != 0U ? step.first : (order.empty() ? writes.front() : order.front());
            std::vector<rasm_rhino_join> joins = scene::drag_slice(rows, part, rows.joins, &rasm_rhino_drag::joins) | std::views::filter([&](const rasm_rhino_join& join) {
                return !scene::is_locked(rows, join.component) && !std::ranges::contains(order, join.component);
            }) | std::ranges::to<std::vector>();
            const ON_Xform placed = placement_of(reader, scene::slice(rows.motions, reader.row().motions), initials);
            std::vector<double> workspace(3U * initials.size());
            Drag drag{
                .settings = std::move(settings),
                .base = scene::base_of(target, evaluation),
                .initials = std::move(initials),
                .workspace = std::move(workspace),
                .motions = std::move(starts),
                .outer = std::move(outer),
                .frames = motions | std::views::filter(scene::moves_plane) | std::views::transform(&rasm_rhino_motion::components) | std::ranges::to<std::vector>(),
                .order = std::move(order),
                .joins = std::move(joins),
                .inverse = placed.Inverse(),
                .start = pointer.point,
                .sampled = pointer.point,
                .geared = pointer.point,
                .part = part,
                .primary = primary
            };
            Lowering lowering{list, increments.keys(), part};
            interact(target, pointer.at, [&](scene::Interaction& next) {
                next.pressed = scene::Press{.part = part, .faulted = false};
                next.modifiers = pointer.modifiers;
            });
            return Hold{new Holding{.list = list, .lowering = std::move(lowering), .increments = std::move(increments), .drag = std::move(drag), .document = document}};
        });
    };
    return values::require(part < rows.parts.size(), values::Rhino_error::out_of_range).and_then([&] { return writes_of(rows, part); }).and_then([&](const auto& writes) {
        return std::invoke(evaluate_at).and_then([&](scene::Evaluation& evaluation) { return acquire(writes, evaluation); });
    });
}

}

// --- [MOTION]

auto rail_of(const scene::Reader& reader, const rasm_rhino_rail& rail) -> std::shared_ptr<const ON_Curve> {
    return rail.places.count != 0U ? std::shared_ptr<const ON_Curve>{curve_of(reader, rail.places, rail.degree, rasm_rhino_path_flags{})}
                                   : reader.rows().geometries[rail.geometry].visit(values::Overloaded{
                                         [](const std::shared_ptr<const ON_Curve>& curve) { return curve; },
                                         [](const auto&) -> std::shared_ptr<const ON_Curve> { __builtin_verbose_trap("rasm-rhino", "rail geometry decoded as a curve holds another class"); }
                                     });
}

// --- [VALUES]

auto press(const std::shared_ptr<scene::List>& list, std::uint32_t part, const CRhinoViewport& viewport, const Pointer& pointer, std::uint32_t document) -> std::expected<Hold, values::Rhino_error> {
    return press_at(list, part, pointer, document, [&] { return evaluation_at(*list, viewport, pointer.at); });
}

auto press(const std::shared_ptr<scene::List>& list, std::uint32_t part, const ON_3dPoint& origin, std::uint32_t document, scene::Clock::time_point now) -> std::expected<Hold, values::Rhino_error> {
    return press_at(list, part, Pointer{.point = origin, .at = now}, document, [&] {
        return std::expected<std::reference_wrapper<scene::Evaluation>, values::Rhino_error>{std::ref(scene::viewless(*list, now))};
    });
}

auto press(const std::shared_ptr<scene::List>& list, std::span<const std::uint32_t> components, std::uint32_t document) -> std::expected<Hold, values::Rhino_error> {
    const scene::Rows& rows = *list->rows;
    return values::require(std::ranges::all_of(components, [&rows](std::uint32_t component) { return component < rows.components.size(); }), values::Rhino_error::out_of_range)
        .and_then([&] { return values::require(!std::ranges::all_of(components, [&rows](std::uint32_t component) { return scene::is_locked(rows, component); }), values::Rhino_error::declined); })
        .transform([&] {
            std::flat_map<std::uint32_t, double> increments = components
                                                              | std::views::transform([&rows](std::uint32_t component) { return std::pair{component, rows.components[component].increment}; })
                                                              | std::ranges::to<std::flat_map<std::uint32_t, double>>();
            Lowering lowering{list, increments.keys(), std::nullopt};
            return Hold{new Holding{.list = list, .lowering = std::move(lowering), .increments = std::move(increments), .document = document}};
        });
}

auto move(Holding& held, const CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<void, values::Rhino_error> {
    return values::require(scene::drag_of(*held.list->rows, held.part()).has_value(), values::Rhino_error::declined)
        .and_then([&] { return evaluation_at(*held.list, viewport, pointer.at); })
        .transform([&](scene::Evaluation& evaluation) { follow_motion(evaluation, held, pointer, viewport); });
}

auto apply_move(Holding& held, const CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<ON_Xform, values::Rhino_error> {
    return move(held, viewport, pointer).transform([&] {
        const scene::Reader base{held.drag->base.snapshot, held.drag->base.evaluation, held.drag->part};
        const auto currents = std::span{held.drag->workspace}.first(held.drag->initials.size());
        currents_of(held, currents);
        return ON_Xform{placement_of(base, scene::slice(base.rows().motions, base.row().motions), currents) * held.drag->inverse};
    });
}

auto apply_move(Holding& held, const ON_Xform& from_start, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return values::require(held.drag && from_start.IsValid(), values::Rhino_error::declined).and_then([&] {
        const ON_3dPoint point = from_start * held.drag->start;
        return values::require(point.IsValid(), values::Rhino_error::invalid).transform([&] {
            follow_motion(scene::viewless(*held.list, now), held, Pointer{.point = point, .at = now}, std::nullopt, from_start);
        });
    });
}

auto apply_move(Holding& held, std::uint32_t component, double value, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return values::require(held.increments.contains(component) && !scene::is_locked(*held.list->rows, component), values::Rhino_error::declined)
        .and_then([value] { return values::valid(value); })
        .transform([&](double accepted) { std::invoke(held.drag ? assign_joined : assign_alone, held, component, accepted, now); });
}

auto step_value(const scene::List& list, std::uint32_t component, double value, double steps) -> double {
    const rasm_rhino_component& row = list.rows->components[component];
    const auto range = std::bit_cast<ON_Interval>(row.range);
    return std::clamp(round_to(row, row.increment, value, steps), range.Min(), range.Max());
}

auto increments_across(const scene::List& list, std::uint32_t component) -> double {
    const rasm_rhino_component& row = list.rows->components[component];
    const auto soft = std::bit_cast<ON_Interval>(row.soft);
    const ON_Interval shown = soft.IsInterval() ? soft : std::bit_cast<ON_Interval>(row.range);
    return std::max(steps_of(row, row.increment, shown.Max())
                        .and_then([&row, &shown](double high) { return steps_of(row, row.increment, shown.Min()).transform([high](double low) { return high - low; }); })
                        .value_or(0.0),
        0.0);
}

auto rest_of(const scene::List_snapshot& list, std::uint32_t component) -> std::optional<double> {
    const std::span<const rasm_rhino_scalar> rest = scene::slice(list.rows->scalars, list.rows->components[component].rest);
    return rest.empty() ? std::nullopt : std::optional{rest.front().constant};
}

auto gear_of(std::uint32_t modifiers) -> double {
    const CRhinoAppModelAidSettings& aids = RhinoApp().AppSettings().ModelAidSettings();
    const auto ratio = [&aids, modifiers](NSEventModifierFlags flag, double step) {
        return (static_cast<NSEventModifierFlags>(modifiers) & flag) != 0U && std::isnormal(aids.m_nudge_key_step) && std::isnormal(step) ? step / aids.m_nudge_key_step : 1.0;
    };
    return ratio(NSEventModifierFlagShift, aids.m_shift_nudge_key_step) * ratio(NSEventModifierFlagCommand, aids.m_ctrl_nudge_key_step);
}

// --- [EVENTS]

namespace {

auto encode(const Event& event, std::span<const double> values) -> rasm_rhino_display_event {
    return {
        .values = values.data(),
        .text = {.units = event.text.data(), .count = event.text.size()},
        .replacement = event.replacement ? &*event.replacement : nullptr,
        .value_count = values.size(),
        .xform = std::bit_cast<rasm_rhino_xform>(event.xform),
        .point = std::bit_cast<rasm_rhino_point>(event.point),
        .object = event.object,
        .component = event.component,
        .edit = event.edit,
        .kind = event.kind,
        .reserved = 0U,
        .parts = nullptr,
        .part_count = 0U
    };
}

auto values_for(const scene::List& list, rasm_rhino_display_event_kind kind) -> std::vector<double> {
    return kind == rasm_rhino_display_event_kind_moved || kind == rasm_rhino_display_event_kind_dropped ? scene::values_of(list, &scene::Value::current) : std::vector<double>{};
}

auto release(Holding& held, scene::Clock::time_point now) -> void {
    held.lowering.stop();
    interact(*held.list, now, [&held](scene::Interaction& next) { next.pressed = next.pressed.and_then([&held](scene::Press pressed) { return held.drag ? std::nullopt : std::optional{pressed}; }); });
    scene::settle(*held.list);
}

auto abandon(scene::List& list, std::uint32_t document) -> void {
    scene::restore(list);
    notify(list, {.object = {.document = document, .id = {}}, .kind = rasm_rhino_display_event_kind_canceled});
    scene::redraw(list);
}

}

auto raise(const scene::List& list, const Event& event) -> std::expected<void, values::Rhino_error> { return list.registration.ask(encode(event, values_for(list, event.kind))); }

auto notify(const scene::List& list, const Event& event) -> void { list.registration.notify(encode(event, values_for(list, event.kind))); }

auto result_of(const std::expected<void, values::Rhino_error>& outcome) noexcept -> CRhinoCommand::result {
    return outcome ? CRhinoCommand::success : outcome.error() == values::Rhino_error::declined ? CRhinoCommand::cancel : CRhinoCommand::failure;
}

auto Cancel_hold::operator()(Holding* held) const noexcept -> void {
    const std::unique_ptr<Holding> owned{held};
    const auto now = scene::Clock::now();
    values::contain([&owned, now] {
        release(*owned, now);
        abandon(*owned->list, owned->document);
    });
}

auto drop(Hold held, scene::Clock::time_point now, std::optional<void*&> replacement) -> std::expected<void, values::Rhino_error> {
    const std::unique_ptr<Holding> owned{held.release()};
    scene::List& list = *owned->list;
    release(*owned, now);
    const auto outcome = raise(list, {.replacement = replacement, .object = {.document = owned->document, .id = {}}, .kind = rasm_rhino_display_event_kind_dropped})
                             .or_else([&](values::Rhino_error refusal) -> std::expected<void, values::Rhino_error> {
                                 abandon(list, owned->document);
                                 return std::unexpected{refusal};
                             });
    scene::hold(list);
    return outcome;
}

auto dismiss(Hold held, scene::Clock::time_point now) -> void {
    const std::unique_ptr<Holding> owned{held.release()};
    std::ranges::for_each(values::borrowed(owned.get()), [now](Holding& ended) { release(ended, now); });
}

}
