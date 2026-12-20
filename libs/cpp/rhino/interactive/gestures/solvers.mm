#include "rhino/interactive/gestures/solvers.hpp"

#import <AppKit/NSEvent.h>
#import <AppKit/NSHapticFeedback.h>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <flat_set>
#include <functional>
#include <initializer_list>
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
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"

namespace rhino::interactive::gestures {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Resolution {
    std::span<double> currents;
    std::span<double> requested;
    std::span<double> resolved;
    std::optional<Capture> capture{};
    bool clamped{};
};

// --- [INCREMENTS]

auto grid_of(const Drag& drag, const scene::Reader& reader, const ON_Xform& outer, const CRhinoViewport& viewport) -> std::optional<Snap_grid> {
    const auto motions = scene::drag_motions(reader.rows(), drag.part);
    const auto& grid = viewport.ConstructionPlane();
    const auto planar_grid = [&] -> std::optional<Snap_grid> {
        const auto planar =
            drag.settings.constraint.visit(values::Overloaded{[&grid](const ON_Plane& plane) { return plane.zaxis.IsParallelTo(grid.m_plane.zaxis) != 0; }, [](const auto&) static { return false; }});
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
    const bool enabled = !motions.empty() && drag.settings.sets(rhino_drag_flags_grid_snap) && RhinoApp().AppSettings().GridSnap() && grid.m_snap_spacing > 0.0 && ON_IsValid(grid.m_snap_spacing);
    const auto planar = [&] { return motions.size() > 1U || (motions.front().kind == rhino_motion_kind_translate && drag.motions.front().frame.count == 2U); };
    return !enabled ? std::nullopt : planar() ? planar_grid() : axis().and_then(rail);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

auto resolution_of(Holding& held) -> Resolution {
    const std::span<double> workspace = held.drag->workspace;
    const std::size_t count = held.drag->initials.size();
    const Resolution resolution{.currents = workspace.first(count), .requested = workspace.subspan(count, count), .resolved = workspace.last(count)};
    std::ranges::for_each(held.lowering.components(), [&](std::uint32_t component) {
        const double current = held.list->values[component].current;
        resolution.currents[component] = current;
        resolution.requested[component] = current;
        resolution.resolved[component] = current;
    });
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

auto join(const scene::Reader& reader, const Holding& held, std::uint32_t primary, const Resolution& resolution) -> bool {
    const Drag& drag = *held.drag;
    const auto members = drag.joins
                         | std::views::filter([&](const rhino_join& join) { return held.lowering.components().contains(join.component) && scene::equal(evaluate(reader, join.when), 1.0); })
                         | std::views::transform(&rhino_join::component)
                         | std::ranges::to<std::vector>();
    const auto shared = [&] {
        const double asked = resolution.resolved[primary] - drag.initials[primary];
        const auto travel_of = [&](std::uint32_t component) {
            const double initial = drag.initials[component];
            const ON_Interval limit = limit_of(reader.rows(), component, initial + asked);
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
        return clamped;
    };
    return !members.empty() && shared();
}

// --- [FEEDBACK]

auto feel(std::initializer_list<values::Row<NSHapticFeedbackPattern, bool>> feedback) -> void {
    std::ranges::for_each(feedback | std::views::filter(&values::Row<NSHapticFeedbackPattern, bool>::decoded),
        [](const auto& row) static { [NSHapticFeedbackManager.defaultPerformer performFeedbackPattern:row.encoded performanceTime:NSHapticFeedbackPerformanceTimeDefault]; });
}

// --- [APPLYING]

auto apply_resolution(const scene::Reader& reader, Holding& held, std::uint32_t primary, Resolution resolution, scene::Clock::time_point now) -> void {
    const bool clamped = join(reader, held, primary, resolution) || resolution.clamped;
    Drag& drag = *held.drag;
    scene::List& list = *held.list;
    const scene::Rows& rows = *list.rows;
    const bool aligned = resolution.capture && (!drag.capture || drag.capture->magnet != resolution.capture->magnet || drag.capture->name != resolution.capture->name);
    const bool stepped = (clamped && !drag.clamped) || std::ranges::any_of(held.increments.keys(), [&](std::uint32_t component) {
        return crosses_step(rows, component, resolution.currents[component], resolution.resolved[component]);
    });
    std::ranges::for_each(held.increments.keys() | std::views::filter([&rows](std::uint32_t written) { return !scene::is_locked(rows, written); }), [&](std::uint32_t component) {
        const bool asked = component == primary || std::ranges::contains(drag.order, component);
        const double current = resolution.resolved[component];
        scene::track(list, component, current, asked ? resolution.requested[component] : current);
        resolution.currents[component] = current;
    });
    feel({{.encoded = NSHapticFeedbackPatternAlignment, .decoded = aligned}, {.encoded = NSHapticFeedbackPatternLevelChange, .decoded = stepped}});
    drag.capture = std::move(resolution.capture);
    drag.clamped = clamped;
    held.lowering.mark(now);
}

auto follow_motion(scene::Evaluation& evaluation, Holding& held, const Pointer& pointer, std::optional<const CRhinoViewport&> viewport, std::optional<ON_Xform> from_start = std::nullopt) -> void {
    Drag& drag = *held.drag;
    const scene::List& list = *held.list;
    const scene::Rows& rows = *list.rows;
    const scene::Reader reader{list, evaluation, drag.part};
    const scene::Reader base{drag.base.snapshot, drag.base.evaluation, drag.part};
    const std::span<const rhino_motion> motions = scene::drag_motions(rows, drag.part);
    const bool exact = pointer.typed || pointer.snap || from_start;
    const bool ruled = (pointer.modifiers & NSEventModifierFlagShift) != 0U;
    const bool bypass = (pointer.modifiers & NSEventModifierFlagOption) != 0U;
    const bool geared = !exact && reader.row().frame_kind == rhino_frame_kind_facing;
    const bool grid = !exact && !bypass && drag.grid.has_value();
    drag.geared = grid ? drag.grid->snapped(pointer.point) : geared ? drag.geared + (pointer.point - drag.sampled) * gear_of(pointer.modifiers) : pointer.point;
    drag.sampled = pointer.point;
    Resolution resolution = resolution_of(held);
    resolution.capture = pointer.snap.transform([](const Snap_mark& mark) { return Capture{.at = mark.point, .name = ON_wString{RhinoApp().OsnapName(mark.mode)}}; });
    const std::span<double> requested = resolution.requested;
    const std::span<double> resolved = resolution.resolved;
    const bool precise = exact || grid;
    const auto entered = [&](double value) {
        requested[drag.primary] = value;
        return std::span<const std::uint32_t>{&drag.primary, 1U};
    };
    const auto sampled = [&] {
        const auto rolling = [&](const ON_3dPoint& place) {
            const ON_3dPoint pixel = evaluation.screen * place;
            return viewport->MouseTrackballVector(static_cast<int>(std::lround(pixel.x * evaluation.dpi)), static_cast<int>(std::lround(pixel.y * evaluation.dpi)));
        };
        const bool rolls = !precise && viewport && std::ranges::any_of(motions, [](const rhino_motion& motion) { return motion.kind == rhino_motion_kind_rotate && std::popcount(motion.axes) > 1; });
        const Sample sample{
            .ray = pointer.ray,
            .trackball = rolls ? std::optional{std::array{rolling(drag.start), rolling(pointer.point)}} : std::nullopt,
            .transform = from_start,
            .constrained = pointer.snap.has_value() || drag.settings.constraint.visit(values::Overloaded{[](std::monostate) { return false; }, [](const auto&) { return true; }}),
            .snapped = precise
        };
        invert(base, drag, sample, resolution.currents, requested, held.increments);
        return std::span<const std::uint32_t>{drag.order};
    };
    const auto components = pointer.typed ? entered(*pointer.typed) : sampled();
    const std::span<const rhino_range> frames = pointer.typed ? std::span<const rhino_range>{} : std::span{drag.frames};
    const auto in_frame = [&](std::uint32_t component) { return std::ranges::any_of(frames, [component](rhino_range frame) { return scene::contains(frame, component); }); };
    const auto increment = [&](std::uint32_t component) {
        const double stated = increment_of(held.increments, component);
        const bool adaptive = drag.settings.sets(rhino_drag_flags_ruler_snap);
        const bool free = drag.settings.sets(rhino_drag_flags_free_ruler);
        const auto stepped = [&] { return ruled || adaptive ? tick_of(reader, component, ruled).value_or(free || adaptive ? 0.0 : stated) : free ? 0.0 : stated; };
        return discrete(format_of(list, component)) ? stated : bypass ? 0.0 : stepped();
    };
    std::ranges::for_each(components | std::views::filter(std::not_fn(in_frame)), [&](std::uint32_t component) {
        const scene::Scale scale = scene::scale_of(rows.components[component]);
        const ON_Interval limit = scale.side_of(requested[component]);
        const bool wraps = precise && scale.curve.kind == rhino_scale_curve_kind_periodic && scale.curve.parameter > 0.0 && std::isnormal(scale.curve.parameter);
        const double inside = wraps ? scale.wrapped(requested[component]) : std::clamp(requested[component], limit.Min(), limit.Max());
        resolved[component] = inside;
        const auto pulled = precise || ruled || bypass ? std::nullopt : attract(reader, base, drag, component, resolved, limit);
        resolved[component] = precise ? inside : pulled ? pulled->value : std::clamp(round_to(rows.components[component], increment(component), inside, 0.0), limit.Min(), limit.Max());
        std::ranges::for_each(pulled, [&](const Magnet& magnet) {
            const bool kept = drag.capture && drag.capture->magnet == magnet;
            resolution.capture = Capture{
                .at = placement_of(base, carriers_of(base.rows(), base.part()), resolved) * (drag.inverse * drag.start),
                .name = kept ? drag.capture->name : name_of(reader, magnet, values::borrowed<const CRhinoDoc>(CRhinoDoc::FromRuntimeSerialNumber(held.document))),
                .magnet = magnet
            };
        });
        resolution.clamped = resolution.clamped || (!wraps && !limit.Includes(requested[component]));
    });
    std::ranges::for_each(frames, [&](rhino_range frame) {
        const bool allowed = std::ranges::all_of(scene::indices_of(frame), [&](std::uint32_t component) { return limit_of(rows, component, requested[component]).Includes(requested[component]); });
        std::ranges::copy(scene::slice(allowed ? requested : resolution.currents, frame), scene::slice(resolved, frame).begin());
        resolution.clamped = resolution.clamped || !allowed;
    });
    std::ranges::for_each(pointer.pressure, [&](double force) {
        const double fraction = std::clamp(force, 0.0, 1.0);
        auto pressable = scene::indices_of(scene::drag_of(rows, drag.part)->pressure) | std::views::filter([&rows](std::uint32_t component) { return !scene::is_locked(rows, component); });
        std::ranges::for_each(pressable, [&](std::uint32_t component) {
            std::ranges::for_each(scene::scale_of(rows.components[component]).value_at(fraction), [&](double value) {
                resolved[component] = value;
                requested[component] = value;
            });
        });
    });
    apply_resolution(reader, held, drag.primary, std::move(resolution), pointer.at);
}

auto assign_joined(Holding& held, std::uint32_t component, double value, scene::Clock::time_point now) -> void {
    const scene::Reader reader{*held.list, scene::viewless(*held.list, now), held.drag->part};
    const ON_Interval limit = limit_of(reader.rows(), component, value);
    Resolution resolution = resolution_of(held);
    resolution.requested[component] = value;
    resolution.resolved[component] = std::clamp(value, limit.Min(), limit.Max());
    resolution.clamped = !limit.Includes(value);
    apply_resolution(reader, held, component, std::move(resolution), now);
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

}

auto Motion_start::at(const scene::Reader& reader, const rhino_motion& motion, std::span<const double> initials) -> Motion_start {
    const auto components = scene::slice(initials, motion.components);
    const auto held = [components] { return scene::plane_at([components](std::size_t index) { return components[index]; }); };
    const bool local = scene::moves_plane(motion) && motion.kind != rhino_motion_kind_scale;
    const ON_Plane plane = local ? held() : motion.kind == rhino_motion_kind_outward ? station_of(reader, motion) : frame_at(reader, motion.plane, motion.origin);
    Frame frame{.plane = plane, .directions = scene::axes_of(plane), .slots = {}, .count = static_cast<std::size_t>(std::popcount(motion.axes))};
    std::ranges::copy(std::views::indices(frame.slots.size()) | std::views::filter([axes = motion.axes](std::size_t axis) { return (axes & (1U << axis)) != 0U; }), frame.slots.begin());
    const bool slides = motion.kind == rhino_motion_kind_along;
    auto rail = slides ? scene::curve_of(reader, reader.rows().rails[motion.rail]) : nullptr;
    double length{};
    const bool measured = rail && magic_enum::enum_flags_test(reader.rows().rails[motion.rail].flags, rhino_rail_flags_by_length) && rail->GetLength(&length) && std::isnormal(length);
    const ON_Xform placed = motion_of(reader, motion, components);
    return {
        .frame = frame,
        .inverse = placed.Inverse(),
        .station = slides ? placed * ON_3dPoint::Origin : ON_3dPoint::UnsetPoint,
        .rail = std::move(rail),
        .length = measured ? std::optional{length} : std::nullopt
    };
}

auto press(const std::shared_ptr<scene::List>& list, std::uint32_t part, const Pointer& pointer, std::uint32_t document, std::optional<const CRhinoViewport&> viewport)
    -> std::expected<Hold, values::Rhino_error> {
    scene::List& target = *list;
    const scene::Rows& rows = *target.rows;
    const auto acquire = [&](std::vector<std::uint32_t> writes, scene::Evaluation& evaluation) {
        const scene::Reader reader{target, evaluation, part};
        const std::span<const rhino_motion> motions = scene::drag_motions(rows, part);
        std::vector<double> initials = scene::values_of(target, &scene::Value::current);
        auto carriers = outer_of(reader);
        const ON_Xform outer = placement_of(reader, carriers, initials);
        const ON_Xform into = outer.Inverse();
        auto starts = motions | std::views::transform([&](const rhino_motion& motion) { return Motion_start::at(reader, motion, initials); }) | std::ranges::to<std::vector>();
        return settings_of(reader, starts, outer, into * pointer.point, document).transform([&](Settings settings) {
            auto steps = writes | std::views::transform([&reader](std::uint32_t component) { return increment_of(reader, component); }) | std::ranges::to<std::vector>();
            std::flat_map<std::uint32_t, double> increments{std::sorted_unique, std::move(writes), std::move(steps)};
            std::vector<std::uint32_t> order =
                motions | std::views::transform([](const rhino_motion& motion) { return scene::indices_of(motion.components); }) | std::views::join | std::ranges::to<std::vector>();
            const std::uint32_t primary = step_of(target, part).value_or(order.empty() ? increments.keys().front() : order.front());
            std::vector<rhino_join> joins = scene::drag_slice(rows, part, rows.joins, &rhino_drag::joins)
                                            | std::views::filter([&](const rhino_join& join) { return !scene::is_locked(rows, join.component) && !std::ranges::contains(order, join.component); })
                                            | std::ranges::to<std::vector>();
            const ON_Xform placed = placement_of(reader, carriers_of(rows, part), initials);
            auto workspace = std::views::concat(initials, initials, initials) | std::ranges::to<std::vector>();
            const bool scrubs = viewport && settings.sets(rhino_drag_flags_scrub);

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
                .pull = scrubs ? std::optional{scene::pull_of(reader)} : std::nullopt,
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
    return values::require(part < rows.parts.size(), values::Rhino_error::out_of_range).and_then([&] { return writes_of(rows, part); }).and_then([&](auto writes) {
        const auto evaluated =
            viewport ? evaluation_at(target, *viewport, pointer.at) : std::expected<std::reference_wrapper<scene::Evaluation>, values::Rhino_error>{std::ref(scene::viewless(target, pointer.at))};
        return evaluated.and_then([&](scene::Evaluation& evaluation) { return acquire(std::move(writes), evaluation); });
    });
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

}
