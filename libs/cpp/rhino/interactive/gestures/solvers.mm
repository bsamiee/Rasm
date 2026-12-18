#include "rhino/interactive/gestures/solvers.hpp"

#import <AppKit/NSEvent.h>
#import <AppKit/NSHapticFeedback.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>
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
#include <flat_set>
#include <functional>
#include <initializer_list>
#include <iterator>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/interactive/gestures/constraints.hpp"
#include "rhino/interactive/gestures/transforms.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/values/identities.h"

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

// --- [INCREMENTS]

auto grid_of(const Drag& drag, const scene::Reader& reader, const ON_Xform& outer, const CRhinoViewport& viewport) -> std::optional<Snap_grid> {
    const auto motions = scene::drag_slice(reader.rows(), drag.part, reader.rows().motions, &rhino_drag::motions);
    const auto& grid = viewport.ConstructionPlane();
    const auto planar_grid = [&] -> std::optional<Snap_grid> {
        const auto planar = drag.settings.constraint.visit(values::Overloaded{
            [&grid](const ON_Plane& plane) { return plane.zaxis.IsParallelTo(grid.m_plane.zaxis) != 0; },
            [](const auto&) static { return false; }
        });
        return planar ? std::optional<Snap_grid>{Planar_grid{.plane = grid.m_plane, .spacing = grid.m_snap_spacing}} : std::nullopt;
    };
    const auto axis = [&] -> std::optional<ON_Line> {
        const Motion_start& start = drag.motions.front();
        const auto rail = [&] { return ON_Line{outer * start.rail->PointAtStart(), outer * start.rail->PointAtEnd()}; };
        const auto translated = [&] {
            const ON_3dPoint origin = drag.settings.base.value_or(drag.start);
            return ON_Line{origin, origin + outer * start.frame.directions[start.frame.slots.front()]};
        };
        return start.rail && start.rail->IsLinear()                                             ? std::optional{rail()}
               : motions.front().kind == rhino_motion_kind_translate && start.frame.count == 1U ? std::optional{translated()}
                                                                                                : std::nullopt;
    };
    const auto rail = [&](const ON_Line& line) -> std::optional<Snap_grid> {
        const ON_3dVector direction = line.Direction().UnitVector();
        const auto parallel = [&direction](const ON_Plane& frame) { return direction.IsParallelTo(frame.xaxis) || direction.IsParallelTo(frame.yaxis) || direction.IsParallelTo(frame.zaxis); };
        const bool construction = parallel(grid.m_plane);
        const ON_3dPoint origin = construction ? grid.m_plane.origin : ON_3dPoint::Origin;
        const ON_3dVector offset = drag.motions.front().rail || drag.settings.base ? ON_3dVector::ZeroVector : drag.start - reader.placement().frame.origin;
        const ON_3dPoint zero = origin + offset;
        return construction || parallel(ON_Plane::World_xy) ? std::optional<Snap_grid>{ON_Line{zero, zero + grid.m_snap_spacing * direction}} : std::nullopt;
    };
    const bool enabled = !motions.empty() && drag.settings.sets(rhino_drag_flags_grid_snap) && RhinoApp().AppSettings().GridSnap()
                         && grid.m_snap_spacing > 0.0 && ON_IsValid(grid.m_snap_spacing);
    return !enabled ? std::nullopt : motions.size() > 1U ? planar_grid() : axis().and_then(rail);
}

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

auto limit_of(const scene::Rows& rows, std::uint32_t component, double value) -> ON_Interval { return scene::scale_of(rows.components[component]).side_of(value); }

// --- [RESOLUTION]

auto members_of(const scene::Reader& reader, const Holding& held) -> std::vector<std::uint32_t> {
    return held.drag->joins
           | std::views::filter([&](const rhino_join& join) { return held.lowering.components().count(join.component) == 1 && scene::equal(evaluate(reader, join.when), 1.0); })
           | std::views::transform(&rhino_join::component)
           | std::ranges::to<std::vector>();
}

auto join(const scene::Rows& rows, const Drag& drag, std::span<const std::uint32_t> members, std::uint32_t primary, const Resolution& resolution, Outcome outcome) -> Outcome {
    const auto shared = [&] {
        const double asked = resolution.resolved[primary] - drag.initials[primary];
        const auto travel_of = [&](std::uint32_t component) {
            const double initial = drag.initials[component];
            const ON_Interval limit = limit_of(rows, component, initial + asked);
            return ON_Interval{limit.Min() - initial, limit.Max() - initial};
        };
        const std::optional<ON_Interval> window = std::ranges::fold_left(members, std::optional{travel_of(primary)}, [&](std::optional<ON_Interval> open, std::uint32_t component) {
            return open.and_then([&](ON_Interval range) { return range.Intersection(travel_of(component)) ? std::optional{range} : std::nullopt; });
        });
        const double delta = window ? std::clamp(asked, window->Min(), window->Max()) : 0.0;
        const bool clamped = !window || !window->Includes(asked);
        const double target = clamped ? drag.initials[primary] + delta : resolution.resolved[primary];
        resolution.resolved[primary] = target;
        std::ranges::for_each(members, [&](std::uint32_t component) { resolution.resolved[component] = drag.initials[component] + delta; });
        return Outcome{.capture = std::move(outcome.capture), .clamped = outcome.clamped || clamped};
    };
    return members.empty() ? std::move(outcome) : shared();
}

// --- [FEEDBACK]

auto feel(std::initializer_list<values::Row<NSHapticFeedbackPattern, bool>> feedback) -> void {
    std::ranges::for_each(feedback | std::views::filter(&values::Row<NSHapticFeedbackPattern, bool>::decoded),
        [](const auto& row) static { [NSHapticFeedbackManager.defaultPerformer performFeedbackPattern:row.encoded performanceTime:NSHapticFeedbackPerformanceTimeDefault]; });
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
    const bool aligned = outcome.capture && (!drag.capture || drag.capture->magnet != outcome.capture->magnet || drag.capture->name != outcome.capture->name);
    const bool stepped = (outcome.clamped && !drag.clamped) || std::ranges::any_of(held.increments.keys(), [&](std::uint32_t component) {
        return crosses_step(rows, component, resolution.currents[component], resolution.resolved[component]);
    });
    feel({{.encoded = NSHapticFeedbackPatternAlignment, .decoded = aligned}, {.encoded = NSHapticFeedbackPatternLevelChange, .decoded = stepped}});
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
    const std::span<const rhino_motion> motions = scene::drag_slice(rows, drag.part, rows.motions, &rhino_drag::motions);
    const auto rolling = [&](const ON_3dPoint& place) {
        const ON_3dPoint pixel = evaluation.screen * place;
        return viewport->MouseTrackballVector(static_cast<int>(std::lround(pixel.x * evaluation.dpi)), static_cast<int>(std::lround(pixel.y * evaluation.dpi)));
    };
    const bool rolls = viewport && std::ranges::any_of(motions, [](const rhino_motion& motion) { return motion.kind == rhino_motion_kind_rotate && std::popcount(motion.axes) > 1; });
    const auto trackball = rolls ? std::optional{std::array{rolling(drag.sampled), rolling(pointer.point)}} : std::nullopt;
    const bool exact = pointer.typed || pointer.snap || from_start;
    const bool ruled = (pointer.modifiers & NSEventModifierFlagShift) != 0U;
    const bool bypass = (pointer.modifiers & NSEventModifierFlagOption) != 0U;
    const bool geared = !exact && reader.row().frame_kind == rhino_frame_kind_facing;
    const bool grid = !exact && !bypass && drag.grid.has_value();
    drag.geared = grid ? drag.grid->snapped(pointer.point)
                  : geared ? drag.geared + (pointer.point - drag.sampled) * gear_of(pointer.modifiers)
                           : pointer.point;
    drag.sampled = pointer.point;
    const Resolution resolution = resolution_of(held);
    const std::span<double> requested = resolution.requested;
    const std::span<double> resolved = resolution.resolved;
    const bool single = pointer.typed.has_value();
    const std::span<const std::uint32_t> components = single ? std::span{&drag.primary, 1U} : std::span{drag.order};
    const std::span<const rhino_range> frames = single ? std::span<const rhino_range>{} : std::span{drag.frames};
    const auto assign_typed = [&] { requested[drag.primary] = *pointer.typed; };
    const auto solve_motion = [&] {
        invert(base,
            drag,
            Sample{
                .ray = pointer.ray,
                .trackball = trackball,
                .transform = from_start,
                .constrained = pointer.snap.has_value() || drag.settings.constraint.visit(values::Overloaded{[](std::monostate) { return false; }, [](const auto&) { return true; }}),
                .snapped = exact || grid
            },
            resolution.currents,
            requested,
            held.increments);
    };
    single ? assign_typed() : solve_motion();
    const auto members = members_of(reader, held);
    const auto in_frame = [&](std::uint32_t component) { return std::ranges::any_of(frames, [component](rhino_range frame) { return scene::contains(frame, component); }); };
    const auto increment = [&](std::uint32_t component) {
        const auto found = held.increments.find(component);
        const double stated = found == held.increments.end() ? 0.0 : found->second;
        const rhino_format& format = rows.formats[rows.components[component].format];
        const bool discrete = format.kind == rhino_format_kind_item || (format.kind == rhino_format_kind_number && format.digits == 0);
        const bool adaptive = drag.settings.sets(rhino_drag_flags_ruler_snap);
        const bool free = drag.settings.sets(rhino_drag_flags_free_ruler);
        return discrete ? stated : bypass ? 0.0 : ruled || adaptive ? tick_of(reader, component, ruled).value_or(free || adaptive ? 0.0 : stated) : free ? 0.0 : stated;
    };
    const auto snapped = pointer.snap.transform([](const Snap_mark& mark) { return Capture{.at = mark.point, .name = ON_wString{RhinoApp().OsnapName(mark.mode)}}; });
    const bool precise = exact || grid;
    Outcome outcome{.capture = snapped};
    std::ranges::for_each(components | std::views::filter(std::not_fn(in_frame)), [&](std::uint32_t component) {
        const ON_Interval limit = limit_of(rows, component, requested[component]);
        const double inside = std::clamp(requested[component], limit.Min(), limit.Max());
        resolved[component] = inside;
        const auto pulled = precise || ruled || bypass ? std::nullopt : attract(reader, base, drag, component, resolved, limit);
        resolved[component] = precise ? inside : pulled ? pulled->value : std::clamp(round_to(rows.components[component], increment(component), inside, 0.0), limit.Min(), limit.Max());
        const auto captured = [&](const Magnet& magnet) {
            const bool kept = drag.capture && drag.capture->magnet == magnet;
            return Capture{
                .at = placement_of(base, carriers_of(base.rows(), base.part()), resolved) * (drag.inverse * drag.start),
                .name = kept ? drag.capture->name : name_of(reader, magnet, values::borrowed<const CRhinoDoc>(CRhinoDoc::FromRuntimeSerialNumber(held.document))),
                .magnet = magnet
            };
        };
        outcome = Outcome{.capture = pulled.transform(captured).or_else([&outcome] { return std::move(outcome.capture); }), .clamped = outcome.clamped || !limit.Includes(requested[component])};
    });
    std::ranges::for_each(frames, [&](rhino_range frame) {
        const bool allowed = std::ranges::all_of(scene::indices_of(frame), [&](std::uint32_t component) { return limit_of(rows, component, requested[component]).Includes(requested[component]); });
        std::ranges::copy(scene::slice(allowed ? requested : resolution.currents, frame), scene::slice(resolved, frame).begin());
        outcome.clamped = outcome.clamped || !allowed;
    });
    auto pressable = scene::indices_of(scene::drag_of(rows, drag.part)->pressure) | std::views::filter([&rows](std::uint32_t component) { return !scene::is_locked(rows, component); });
    std::ranges::for_each(pressable, [&](std::uint32_t component) {
        std::ranges::for_each(pointer.pressure.and_then([&](double force) { return scene::scale_of(rows.components[component]).value_at(std::clamp(force, 0.0, 1.0)); }), [&](double value) {
            resolved[component] = value;
            requested[component] = value;
        });
    });
    apply_resolution(held, drag.primary, resolution, join(rows, drag, members, drag.primary, resolution, std::move(outcome)), pointer.at);
}

auto assign_joined(Holding& held, std::uint32_t component, double value, scene::Clock::time_point now) -> void {
    const scene::Reader reader{*held.list, scene::viewless(*held.list, now), held.drag->part};
    const ON_Interval limit = limit_of(reader.rows(), component, value);
    const Resolution resolution = resolution_of(held);
    resolution.requested[component] = value;
    resolution.resolved[component] = std::clamp(value, limit.Min(), limit.Max());
    apply_resolution(held, component, resolution, join(reader.rows(), *held.drag, members_of(reader, held), component, resolution, Outcome{.clamped = !limit.Includes(value)}), now);
}

auto assign_alone(Holding& held, std::uint32_t component, double value, scene::Clock::time_point now) -> void {
    scene::List& list = *held.list;
    const ON_Interval limit = limit_of(*list.rows, component, value);
    const double inside = std::clamp(value, limit.Min(), limit.Max());
    const bool stepped = !limit.Includes(value) || crosses_step(*list.rows, component, list.values[component].current, inside);
    feel({{.encoded = NSHapticFeedbackPatternLevelChange, .decoded = stepped}});
    scene::track(list, component, inside, value);
    held.lowering.mark(now);
}

// --- [PRESSING]

auto writes_of(const scene::Rows& rows, std::uint32_t part) -> std::expected<std::vector<std::uint32_t>, values::Rhino_error> {
    const rhino_part& row = rows.parts[part];
    auto writes = std::views::concat(rows.facts[part].writes, scene::indices_of(row.step), scene::indices_of(row.scroll)) | std::ranges::to<std::flat_set<std::uint32_t>>();
    const bool enabled = !magic_enum::enum_flags_test(row.flags, rhino_part_flags_disabled) && !magic_enum::enum_flags_test(rows.presence, rhino_presence_flags_disabled);
    return values::require(enabled && !std::ranges::all_of(writes, std::bind_front(scene::is_locked, std::cref(rows))), values::Rhino_error::declined).transform([&writes] {
        return std::move(writes).extract();
    });
}

auto frame_of(const scene::Reader& reader, const rhino_motion& motion) -> Frame {
    const auto held = [&] { return scene::plane_at([&](std::size_t index) { return reader.list().values[motion.components.first + index].current; }); };
    const ON_Plane plane = scene::moves_plane(motion) ? held() : motion.kind == rhino_motion_kind_outward ? station_of(reader, motion) : frame_at(reader, motion.plane, motion.origin);
    Frame frame{.plane = plane, .directions = {plane.xaxis, plane.yaxis, plane.zaxis}, .slots = {}, .count = static_cast<std::size_t>(std::popcount(motion.axes))};
    std::ranges::copy(std::views::indices(frame.slots.size()) | std::views::filter([axes = motion.axes](std::size_t axis) { return (axes & (1U << axis)) != 0U; }), frame.slots.begin());
    return frame;
}

auto start_of(const scene::Reader& reader, const rhino_motion& motion, std::span<const double> initials) -> Motion_start {
    const bool slides = motion.kind == rhino_motion_kind_along;
    auto rail = slides ? rail_of(reader, reader.rows().rails[motion.rail]) : nullptr;
    double length{};
    const bool measured = rail && magic_enum::enum_flags_test(reader.rows().rails[motion.rail].flags, rhino_rail_flags_by_length) && rail->GetLength(&length) && std::isnormal(length);
    const ON_Xform placed = motion_of(reader, motion, scene::slice(initials, motion.components));
    return {
        .frame = frame_of(reader, motion),
        .inverse = placed.Inverse(),
        .station = slides ? placed * ON_3dPoint::Origin : ON_3dPoint::UnsetPoint,
        .rail = std::move(rail),
        .length = measured ? std::optional{length} : std::nullopt
    };
}

auto press_at(const std::shared_ptr<scene::List>& list, std::uint32_t part, const Pointer& pointer, std::uint32_t document, std::optional<const CRhinoViewport&> viewport)
    -> std::expected<Hold, values::Rhino_error> {
    scene::List& target = *list;
    const scene::Rows& rows = *target.rows;
    const auto acquire = [&](const std::vector<std::uint32_t>& writes, scene::Evaluation& evaluation) {
        const scene::Reader reader{target, evaluation, part};
        const std::span<const rhino_motion> motions = scene::drag_slice(rows, part, rows.motions, &rhino_drag::motions);
        std::vector<double> initials = scene::values_of(target, &scene::Value::current);
        auto carriers = outer_of(reader);
        const ON_Xform outer = placement_of(reader, carriers, initials);
        const ON_Xform into = outer.Inverse();
        std::vector<Motion_start> starts = motions | std::views::transform([&](const rhino_motion& motion) { return start_of(reader, motion, initials); }) | std::ranges::to<std::vector>();
        return settings_of(reader, starts, outer, into * pointer.point, document).transform([&](Settings settings) {
            std::flat_map<std::uint32_t, double> increments{
                std::sorted_unique, writes, writes | std::views::transform([&reader](std::uint32_t component) { return increment_of(reader, component); }) | std::ranges::to<std::vector>()
            };
            std::vector<std::uint32_t> order =
                motions | std::views::transform([](const rhino_motion& motion) { return scene::indices_of(motion.components); }) | std::views::join | std::ranges::to<std::vector>();
            const rhino_range step = reader.row().step;
            const std::uint32_t primary = step.count != 0U ? step.first : (order.empty() ? writes.front() : order.front());
            std::vector<rhino_join> joins = scene::drag_slice(rows, part, rows.joins, &rhino_drag::joins)
                                            | std::views::filter([&](const rhino_join& join) { return !scene::is_locked(rows, join.component) && !std::ranges::contains(order, join.component); })
                                            | std::ranges::to<std::vector>();
            const ON_Xform placed = placement_of(reader, carriers_of(rows, part), initials);
            std::vector<double> workspace(3U * initials.size());

            Drag drag{
                .settings = std::move(settings),
                .base = scene::base_of(target, evaluation),
                .initials = std::move(initials),
                .workspace = std::move(workspace),
                .motions = std::move(starts),
                .outer = std::move(carriers),
                .frames = motions | std::views::filter(scene::moves_plane) | std::views::transform(&rhino_motion::components) | std::ranges::to<std::vector>(),
                .order = std::move(order),
                .joins = std::move(joins),
                .inverse = placed.Inverse(),
                .start = pointer.point,
                .sampled = pointer.point,
                .geared = pointer.point,
                .screen = pointer.screen,
                .pull = viewport && scene::drag_of(rows, part).transform([](const rhino_drag& row) { return magic_enum::enum_flags_test(row.flags, rhino_drag_flags_scrub); }).value_or(false)
                            ? std::optional{scene::pull_of(reader)}
                            : std::nullopt,
                .part = part,
                .primary = primary
            };
            drag.grid = viewport.and_then([&](const CRhinoViewport& view) { return grid_of(drag, reader, outer, view); });
            Lowering lowering{list, increments.keys(), part};
            lowering.mark(pointer.at);
            interact(target, pointer.at, [&](scene::Interaction& next) {
                next.pressed = scene::Press{.part = part, .faulted = false};
                next.modifiers = pointer.modifiers;
            });
            return Hold{new Holding{.list = list, .lowering = std::move(lowering), .increments = std::move(increments), .drag = std::move(drag), .document = document}};
        });
    };
    return values::require(part < rows.parts.size(), values::Rhino_error::out_of_range).and_then([&] { return writes_of(rows, part); }).and_then([&](const auto& writes) {
        const auto evaluated =
            viewport ? evaluation_at(target, *viewport, pointer.at) : std::expected<std::reference_wrapper<scene::Evaluation>, values::Rhino_error>{std::ref(scene::viewless(target, pointer.at))};
        return evaluated.and_then([&](scene::Evaluation& evaluation) { return acquire(writes, evaluation); });
    });
}

}

// --- [SHOWING]

auto measured(std::optional<Caption>& held, const Caption_key& caption) -> const scene::Run& {
    return scene::current(held, caption, [](const Caption_key& key) {
        return scene::measure(std::array{scene::Word{.text = key.text, .font = key.style->font}}, *key.rows, *key.style, key.measures[0], key.measures[1]);
    }).run;
}

// --- [VALUES]

auto Snap_grid::snapped(const ON_3dPoint& point) const -> ON_3dPoint {
    return visit(values::Overloaded{
        [&point](const ON_Line& rail) {
            double location{};
            return rail.ClosestPointTo(point, &location) ? point + (std::round(location) - location) * rail.Direction() : point;
        },
        [&point](const Planar_grid& grid) {
            const ON_3dVector from_grid = point - grid.plane.origin;
            const double x = from_grid * grid.plane.xaxis;
            const double y = from_grid * grid.plane.yaxis;
            return point + (stepped(x, grid.spacing) - x) * grid.plane.xaxis + (stepped(y, grid.spacing) - y) * grid.plane.yaxis;
        }
    });
}

auto press(const std::shared_ptr<scene::List>& list, std::uint32_t part, const CRhinoViewport& viewport, const Pointer& pointer, std::uint32_t document) -> std::expected<Hold, values::Rhino_error> {
    return press_at(list, part, pointer, document, viewport);
}

auto press(const std::shared_ptr<scene::List>& list, std::uint32_t part, const ON_3dPoint& origin, std::uint32_t document, scene::Clock::time_point now) -> std::expected<Hold, values::Rhino_error> {
    return press_at(list, part, Pointer{.point = origin, .at = now}, document, std::nullopt);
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
        .and_then([&](scene::Evaluation& evaluation) -> std::expected<void, values::Rhino_error> {
            const Drag& drag = *held.drag;
            const auto scrubbed = [&] {
                return scrub(*held.list, drag.part, drag.initials[drag.primary], (pointer.screen - drag.screen) / evaluation.dpi, drag.pull->IsTiny() ? ON_2dVector::XAxis : *drag.pull);
            };
            const auto typed = drag.pull && !pointer.typed && !pointer.snap ? scrubbed().transform([](double value) { return std::optional{value}; })
                                                                            : std::expected<std::optional<double>, values::Rhino_error>{pointer.typed};
            return typed.transform([&](std::optional<double> value) {
                Pointer current = pointer;
                current.typed = value;
                follow_motion(evaluation, held, current, viewport);
            });
        });
}

auto apply_move(Holding& held, const CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<ON_Xform, values::Rhino_error> {
    return move(held, viewport, pointer).transform([&] {
        const scene::Reader base{held.drag->base.snapshot, held.drag->base.evaluation, held.drag->part};
        const auto currents = std::span{held.drag->workspace}.first(held.drag->initials.size());
        currents_of(held, currents);
        return ON_Xform{placement_of(base, carriers_of(base.rows(), base.part()), currents) * held.drag->inverse};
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

// --- [EVENTS]

namespace {

auto encode(const scene::List& list, const Event& event, std::span<const double> values, std::span<const std::uint32_t> components = {}) -> rhino_display_event {
    constexpr auto absent = std::numeric_limits<std::uint32_t>::max();
    const auto pressed = list.interaction.held().transform([&list](std::uint32_t part) { return list.rows->parts[part].step; }).value_or(rhino_range{});
    const auto component = pressed.count != 0U ? pressed.first : components.size() == 1U ? components.front() : absent;
    const bool reports_hover = event.kind == rhino_display_event_kind_hovered || event.kind == rhino_display_event_kind_adopted;
    return {
        .values = values.data(),
        .text = {.units = event.text.data(), .count = event.text.size()},
        .replacement = event.replacement ? &*event.replacement : nullptr,
        .value_count = values.size(),
        .xform = std::bit_cast<rhino_xform>(event.xform),
        .point = std::bit_cast<rhino_point>(event.point),
        .object = event.object,
        .component = event.component,
        .edit = event.edit,
        .kind = event.kind,
        .held = reports_hover ? list.interaction.hovered.value_or(absent) : component,
        .parts = components.data(),
        .part_count = components.size(),
        .scrubbed = nullptr
    };
}

auto release(Holding& held, scene::Clock::time_point now) -> void {
    held.lowering.stop();
    interact(*held.list, now, [&held](scene::Interaction& next) { next.pressed = next.pressed.and_then([&held](scene::Press pressed) { return held.drag ? std::nullopt : std::optional{pressed}; }); });
    scene::settle(*held.list, now);
}

auto abandon(scene::List& list, std::uint32_t document) -> void {
    scene::restore(list);
    notify(list, {.object = {.document = document, .id = {}}, .kind = rhino_display_event_kind_canceled});
    scene::redraw(list);
}

}

auto raise(const scene::List& list, const Event& event) -> std::expected<void, values::Rhino_error> {
    const bool writes = event.kind == rhino_display_event_kind_moved || event.kind == rhino_display_event_kind_dropped;
    const auto editing = writes ? list.editing.lock() : nullptr;
    const auto components = editing ? editing->components | std::views::filter([&list](std::uint32_t component) { return !scene::is_locked(*list.rows, component); })
                                                               | std::ranges::to<std::vector>() : std::vector<std::uint32_t>{};
    const auto values = components | std::views::transform([&list](std::uint32_t component) { return list.values[component].current; }) | std::ranges::to<std::vector>();
    return list.registration.ask(encode(list, event, values, components));
}

auto scrub(const scene::List& list, std::uint32_t part, double initial, const ON_2dVector& delta, const ON_2dVector& axis) -> std::expected<double, values::Rhino_error> {
    double value = initial;
    const rhino_display_event event{
        .values = nullptr,
        .text = {},
        .replacement = nullptr,
        .value_count = 0U,
        .xform = {},
        .point = {.x = initial, .y = delta * axis, .z = std::fabs((delta.x * axis.y) - (delta.y * axis.x))},
        .object = {},
        .component = {},
        .edit = 0U,
        .kind = rhino_display_event_kind_scrub,
        .held = part,
        .parts = nullptr,
        .part_count = 0U,
        .scrubbed = &value
    };
    return list.registration.ask(event).and_then([&value] { return values::valid(value); });
}

auto notify(const scene::List& list, const Event& event) -> void { list.registration.notify(encode(list, event, {})); }

auto result_of(const std::expected<void, values::Rhino_error>& outcome) noexcept -> CRhinoCommand::result {
    return outcome ? CRhinoCommand::success : outcome.error() == values::Rhino_error::declined ? CRhinoCommand::cancel : CRhinoCommand::failure;
}

auto Cancel_hold::operator()(Holding* held) const noexcept -> void {
    const std::unique_ptr<Holding> owned{held};
    const auto now = scene::Clock::now();
    values::contain([&owned, now] {
        const boost::scope::scope_exit released{[&] noexcept { values::contain([&] { release(*owned, now); }); }};
        abandon(*owned->list, owned->document);
    });
}

auto drop(Hold held, scene::Clock::time_point now, std::optional<void*&> replacement) -> std::expected<void, values::Rhino_error> {
    const std::unique_ptr<Holding> owned{held.release()};
    scene::List& list = *owned->list;
    const boost::scope::scope_exit released{[&] noexcept { values::contain([&] { release(*owned, now); }); }};
    const auto outcome = raise(list, {.replacement = replacement, .object = {.document = owned->document, .id = {}}, .kind = rhino_display_event_kind_dropped})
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
