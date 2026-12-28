#include "holds.hpp"

#import <AppKit/NSEvent.h>
#import <AppKit/NSHapticFeedback.h>
#include <boost/scope/scope_exit.hpp>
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
#include <tuple>
#include <utility>
#include <variant>
#include <vector>

#include "captures.hpp"
#include "constraints.hpp"
#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "drags.hpp"
#include "events.hpp"
#include "inversions.hpp"
#include "magnets.hpp"
#include "pointers.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.hpp"
#include "rhino/geometry.hpp"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/evaluations.hpp"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/lists/scenes.hpp"
#include "rhino/widgets/lists/states.hpp"
#include "rhino/widgets/lists/values.hpp"
#include "rhino/widgets/motion/motions.hpp"
#include "rhino/widgets/motion/rails.hpp"
#include "rhino/widgets/motion/scalars.hpp"
#include "rhino/widgets/styles/transitions.hpp"
#include "samples.hpp"
#include "steps.hpp"

using data::outcomes::borrowed;
using data::outcomes::Overloaded;

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Drag_position {
    ON_3dPoint pointer;
    ON_3dPoint geared;
};

struct Sampled {
    std::span<const std::uint32_t> components;
    std::span<const rhino_range> frames;
};

struct Resolution {
    std::span<double> currents;
    std::span<double> requested;
    std::span<double> resolved;
    std::optional<Held_snap> snap{};
    std::optional<Drag_position> position{};
    std::span<const std::optional<Rail_position>> rails{};
    bool clamped{};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto evaluation_at(List& list, const CRhinoViewport& viewport, Clock::time_point now) -> std::expected<std::reference_wrapper<Evaluation>, values::Rhino_error> {
    return values::present(shown_in(list, viewport, now), values::Rhino_error::declined);
}

}

// --- [PRESSING]

namespace {

auto grid_of(const Drag& drag, const Reader& reader, const ON_Xform& outer, const CRhinoViewport& viewport) -> std::optional<Snap_grid> {
    const auto motions = drag_motions(reader.rows(), drag.part);
    const auto& grid = viewport.ConstructionPlane();
    const auto planar_grid = [&] -> std::optional<Snap_grid> {
        const auto planar =
            drag.guide.constraint.visit(Overloaded{[&grid](const ON_Plane& plane) { return plane.zaxis.IsParallelTo(grid.m_plane.zaxis) != 0; }, [](const auto&) static { return false; }});
        return planar ? std::optional<Snap_grid>{Planar_grid{.plane = grid.m_plane, .spacing = grid.m_snap_spacing}} : std::nullopt;
    };
    const auto axis = [&] -> std::optional<ON_Line> {
        const Motion_start& start = drag.motions.front();
        const auto rail = [&] { return ON_Line{outer * start.track->curve->PointAtStart(), outer * start.track->curve->PointAtEnd()}; };
        const auto translated = [&] {
            const ON_3dPoint origin = drag.guide.base.value_or(drag.start);
            return ON_Line{origin, origin + outer * start.frame.directions[start.frame.slots.front()]};
        };
        return start.track && start.track->curve->IsLinear()                                    ? std::optional{rail()}
               : motions.front().kind == rhino_motion_kind_translate && start.frame.count == 1U ? std::optional{translated()}
                                                                                                : std::nullopt;
    };
    const auto rail = [&](const ON_Line& line) -> std::optional<Snap_grid> {
        const ON_3dVector direction = line.Direction().UnitVector();
        const auto parallel = [&direction](const ON_Plane& frame) { return direction.IsParallelTo(frame.xaxis) || direction.IsParallelTo(frame.yaxis) || direction.IsParallelTo(frame.zaxis); };
        const bool construction = parallel(grid.m_plane);
        const ON_3dPoint origin = construction ? grid.m_plane.origin : ON_3dPoint::Origin;
        const ON_3dVector offset = drag.motions.front().track || drag.guide.base ? ON_3dVector::ZeroVector : drag.start - reader.placement().frame.origin;
        const ON_3dPoint zero = origin + offset;
        return construction || parallel(ON_Plane::World_xy) ? std::optional<Snap_grid>{ON_Line{zero, zero + grid.m_snap_spacing * direction}} : std::nullopt;
    };
    const bool enabled = !motions.empty() && drag.guide.sets(rhino_drag_flags_grid_snap) && RhinoApp().AppSettings().GridSnap() && grid.m_snap_spacing > 0.0 && ON_IsValid(grid.m_snap_spacing);
    const auto planar = [&] { return motions.size() > 1U || (motions.front().kind == rhino_motion_kind_translate && drag.motions.front().frame.count == 2U); };
    return !enabled ? std::nullopt : planar() ? planar_grid() : axis().and_then(rail);
}

auto can_acquire(const std::shared_ptr<Authority>& authority, const std::shared_ptr<List>& list, std::uint32_t document) -> bool {
    return authority == nullptr || (authority->document == document && authority->list.lock() == list && authority->active());
}

auto writes_of(const Rows& rows, std::uint32_t part) -> std::expected<std::vector<std::uint32_t>, values::Rhino_error> {
    const rhino_part& row = rows.parts[part];
    auto writes = std::views::concat(rows.facts[part].writes, indices_of(row.step), indices_of(row.scroll)) | std::ranges::to<std::flat_set<std::uint32_t>>();
    const bool enabled = !magic_enum::enum_flags_test(row.flags, rhino_part_flags_disabled) && !magic_enum::enum_flags_test(rows.presence, rhino_presence_flags_disabled);
    return values::require(enabled && !std::ranges::all_of(writes, std::bind_front(is_locked, std::cref(rows))), values::Rhino_error::declined).transform([&writes] {
        return std::move(writes).extract();
    });
}

}

auto press(
    const std::shared_ptr<List>& list, std::uint32_t part, const Pointer& pointer, std::uint32_t document, std::optional<const CRhinoViewport&> viewport, const std::shared_ptr<Authority>& authority)
    -> std::expected<Hold, values::Rhino_error> {
    List& target = *list;
    const Rows& rows = *target.rows;
    const auto take = [&](std::vector<std::uint32_t> writes, Evaluation& evaluation) {
        const Reader reader{target, evaluation, part};
        const std::span<const rhino_motion> motions = drag_motions(rows, part);
        std::vector<double> initials = target.values | std::views::transform(&Value::current) | std::ranges::to<std::vector>();
        auto carriers = outer_of(reader);
        const ON_Xform outer = motion_xform_of(reader, carriers, initials);
        const ON_Xform into = outer.Inverse();
        auto starts = motions | std::views::transform([&](const rhino_motion& motion) { return Motion_start::at(reader, motion, initials); }) | std::ranges::to<std::vector>();
        return guide_of(reader, starts, outer, into * pointer.point, document).transform([&](Guide guide) {
            guide.viewport = viewport.transform([](const CRhinoViewport& view) static { return view.RuntimeSerialNumber(); }).value_or(0U);
            guide.anchor = pointer.point;
            auto steps = writes | std::views::transform([&reader](std::uint32_t component) { return increment_of(reader, component); }) | std::ranges::to<std::vector>();
            std::flat_map<std::uint32_t, double> increments{std::sorted_unique, std::move(writes), std::move(steps)};
            std::vector<std::uint32_t> order =
                motions | std::views::transform([](const rhino_motion& motion) { return indices_of(motion.components); }) | std::views::join | std::ranges::to<std::vector>();
            const std::uint32_t primary = stepped_component(target, part).value_or(order.empty() ? increments.keys().front() : order.front());
            const ON_Xform placed = motion_xform_of(reader, carriers_of(rows, part), initials);
            auto workspace = std::views::concat(initials, initials, initials) | std::ranges::to<std::vector>();
            const bool scrubs = viewport && guide.sets(rhino_drag_flags_scrub);

            std::vector<std::optional<Rail_position>> rail_candidates(starts.size());
            Drag drag{
                .guide = std::move(guide),
                .base = base_of(target, evaluation),
                .initials = std::move(initials),
                .workspace = std::move(workspace),
                .motions = std::move(starts),
                .rail_candidates = std::move(rail_candidates),
                .outer = std::move(carriers),
                .frames = motions | std::views::filter(moves_plane) | std::views::transform(&rhino_motion::components) | std::ranges::to<std::vector>(),
                .order = std::move(order),
                .inverse = placed.Inverse(),
                .start = pointer.point,
                .sampled = pointer.point,
                .geared = pointer.point,
                .screen = pointer.screen,
                .pull = scrubs ? std::optional{pull_of(reader)} : std::nullopt,
                .part = part,
                .primary = primary
            };
            drag.grid = viewport.and_then([&](const CRhinoViewport& view) { return grid_of(drag, reader, outer, view); });
            const ON_UUID port = viewport.transform(&CRhinoViewport::ViewportId).value_or(ON_nil_uuid);
            const auto capture = authority ? authority : acquire(list, part, document, pointer.at, pointer_contact(viewport, pointer));
            capture->retarget(part);
            Hold held{new Holding{
                .list = list,
                .lowering = Lowering{list, increments.keys(), part},
                .increments = std::move(increments),
                .drag = std::move(drag),
                .document = document,
                .viewport = port,
                .authority = capture
            }};
            capture->claim(held->increments.keys());
            interact(target, pointer.at, [&](Interaction& next) {
                next.pressed = Press{.part = part, .faulted = false, .hold = capture->contact.hold};
                next.modifiers = pointer.modifiers;
            });
            return held;
        });
    };
    return values::require(part < rows.parts.size(), values::Rhino_error::out_of_range)
        .and_then([&] { return values::require(can_acquire(authority, list, document), values::Rhino_error::declined); })
        .and_then([&] { return values::require(!viewport || viewport->DocumentRuntimeSerialNumber() == document, values::Rhino_error::mismatched); })
        .and_then([&] { return writes_of(rows, part); })
        .and_then([&](auto writes) {
            const auto evaluated =
                viewport ? evaluation_at(target, *viewport, pointer.at) : std::expected<std::reference_wrapper<Evaluation>, values::Rhino_error>{std::ref(viewless(target, pointer.at))};
            return evaluated.and_then([&](Evaluation& evaluation) { return take(std::move(writes), evaluation); });
        });
}

auto press(const std::shared_ptr<List>& list,
    std::span<const std::uint32_t> components,
    std::uint32_t document,
    Clock::time_point now,
    std::optional<std::uint32_t> part,
    const std::shared_ptr<Authority>& authority) -> std::expected<Hold, values::Rhino_error> {
    const Rows& rows = *list->rows;
    return values::require(
        (!part || *part < rows.parts.size()) && std::ranges::all_of(components, [&rows](std::uint32_t component) { return component < rows.components.size(); }), values::Rhino_error::out_of_range)
        .and_then([&] { return values::require(can_acquire(authority, list, document), values::Rhino_error::declined); })
        .and_then([&] { return values::require(!std::ranges::all_of(components, [&rows](std::uint32_t component) { return is_locked(rows, component); }), values::Rhino_error::declined); })
        .transform([&] {
            std::flat_map<std::uint32_t, double> increments = components
                                                              | std::views::transform([&rows](std::uint32_t component) { return std::pair{component, rows.components[component].increment}; })
                                                              | std::ranges::to<std::flat_map<std::uint32_t, double>>();
            const auto capture = authority ? authority : acquire(list, part, document, now);
            std::ranges::for_each(part, [&](std::uint32_t index) { capture->retarget(index); });
            const auto origin = part.transform([&](std::uint32_t index) { return Part_origin{.rows = list->rows, .part = index}; });
            Hold held{new Holding{
                .list = list,
                .lowering = Lowering{list, increments.keys(), part},
                .increments = std::move(increments),
                .document = document,
                .viewport = std::bit_cast<ON_UUID>(capture->contact.origin.viewport),
                .origin = origin,
                .authority = capture
            }};
            capture->claim(held->increments.keys());
            return held;
        });
}

auto record(Holding& held, const CRhinoViewport& viewport, const Pointer& pointer) -> void {
    std::ranges::for_each(borrowed(held.authority.get()), [&](Authority& authority) {
        authority.at = pointer.at;
        const auto computed = pointer_contact(viewport, pointer);
        const auto observed = [&computed](const rhino_display_pointer& observation) {
            constexpr auto properties = rhino_display_pointer_flags_device | rhino_display_pointer_flags_dpi | rhino_display_pointer_flags_source;
            auto merged = computed;
            merged.device = observation.device;
            merged.dpi = observation.dpi;
            merged.source = observation.source;
            merged.flags = static_cast<rhino_display_pointer_flags>((computed.flags & ~static_cast<std::uint32_t>(properties)) | (observation.flags & properties));
            return merged;
        };
        const bool simultaneous = held.observation && held.observation->at == pointer.at;
        auto sampled = simultaneous ? observed(held.observation->pointer) : computed;
        const bool image = (authority.contact.origin.flags & rhino_display_pointer_flags_source) != 0U;
        const auto omitted = image ? rhino_display_pointer_flags_world : rhino_display_pointer_flags_none;
        sampled.flags = static_cast<rhino_display_pointer_flags>(sampled.flags & ~std::to_underlying(omitted));
        authority.contact.sampled = sampled;
    });
}

auto contact_of(const Holding& held) -> std::optional<rhino_display_contact> {
    return borrowed(held.authority.get()).transform([&](const Authority& authority) {
        auto contact = authority.contact;
        contact.part = held.part().value_or(no_part);
        contact.definition = held.list->defined;
        return contact;
    });
}

// --- [MOVING]

namespace {

auto limit_of(const Rows& rows, std::uint32_t component, double value) -> ON_Interval { return scale_of(rows.components[component]).side_of(value); }

auto resolution_of(Holding& held) -> Resolution {
    const std::span<double> workspace = held.drag->workspace;
    const std::size_t count = held.drag->initials.size();
    const Resolution resolution{.currents = workspace.first(count), .requested = workspace.subspan(count, count), .resolved = workspace.last(count)};
    std::ranges::for_each(held.increments.keys(), [&](std::uint32_t component) {
        const double current = held.list->values[component].current;
        resolution.currents[component] = current;
        resolution.requested[component] = current;
        resolution.resolved[component] = current;
    });
    return resolution;
}

auto join(const Reader& reader, Holding& held, std::uint32_t primary, const Resolution& resolution) -> bool {
    Drag& drag = *held.drag;
    const auto& rows = reader.rows();
    const auto active = [&](const rhino_join& link) {
        return held.lowering.components().contains(link.component) && !is_locked(rows, link.component) && !std::ranges::contains(drag.order, link.component) && equal(evaluate(reader, link.when), 1.0);
    };
    auto& members = drag.joined;
    members.assign_range(drag_slice(rows, reader.part(), rows.joins, &rhino_drag::joins) | std::views::filter(active) | std::views::transform(&rhino_join::component));
    const auto shared = [&] {
        const double requested = resolution.requested[primary] - drag.initials[primary];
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
        std::ranges::for_each(members, [&](std::uint32_t component) {
            resolution.requested[component] = drag.initials[component] + requested;
            resolution.resolved[component] = drag.initials[component] + delta;
        });
        return clamped;
    };
    return !members.empty() && shared();
}

auto feel(std::initializer_list<values::Row<NSHapticFeedbackPattern, bool>> feedback) -> void {
    std::ranges::for_each(feedback | std::views::filter(&values::Row<NSHapticFeedbackPattern, bool>::decoded),
        [](const auto& row) static { [NSHapticFeedbackManager.defaultPerformer performFeedbackPattern:row.encoded performanceTime:NSHapticFeedbackPerformanceTimeDefault]; });
}

auto apply_resolution(const Reader& reader, Holding& held, std::uint32_t primary, Resolution resolution, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    held.authority->at = now;
    const bool clamped = join(reader, held, primary, resolution) || resolution.clamped;
    Drag& drag = *held.drag;
    List& list = *held.list;
    const auto rows = list.rows;
    const auto components = held.increments.keys() | std::views::filter([&rows](std::uint32_t column) { return !is_locked(*rows, column); }) | std::ranges::to<std::vector>();
    const auto asked = components | std::views::transform([&](std::uint32_t column) { return resolution.requested[column]; }) | std::ranges::to<std::vector>();
    auto accepted = components | std::views::transform([&](std::uint32_t column) { return resolution.resolved[column]; }) | std::ranges::to<std::vector>();
    return resolve(held, components, asked, accepted).transform([&] {
        const bool aligned = resolution.snap && (!drag.snap || drag.snap->magnet != resolution.snap->magnet || drag.snap->name != resolution.snap->name);
        const bool stepped = (clamped && !drag.clamped) || std::ranges::any_of(std::views::zip(components, accepted), [&](const auto& column) {
            const auto [component, value] = column;
            return crosses_step(*rows, component, resolution.currents[component], value);
        });
        std::ranges::for_each(std::views::zip(components, asked, accepted), [&](const auto& column) {
            const auto [component, request, value] = column;
            track(list, component, value, request);
            resolution.currents[component] = value;
        });
        std::ranges::for_each(std::views::zip(drag.motions, resolution.rails), [](auto motion) static {
            auto&& [start, candidate] = motion;
            start.rail_position = candidate;
        });
        std::ranges::for_each(resolution.position, [&](const Drag_position& position) {
            drag.sampled = position.pointer;
            drag.geared = position.geared;
        });
        drag.snap = std::move(resolution.snap);
        drag.clamped = clamped;
        held.lowering.mark(now, *held.accepted, held.authority);
        feel({{.encoded = NSHapticFeedbackPatternAlignment, .decoded = aligned}, {.encoded = NSHapticFeedbackPatternLevelChange, .decoded = stepped}});
    });
}

auto follow_motion(const Reader& reader, Holding& held, const Pointer& pointer, std::optional<const CRhinoViewport&> viewport, std::optional<ON_Xform> from_start = std::nullopt)
    -> std::expected<void, values::Rhino_error> {
    Drag& drag = *held.drag;
    const Rows& rows = reader.rows();
    const Reader base{drag.base.snapshot, drag.base.evaluation, drag.part};
    const std::span<const rhino_motion> motions = drag_motions(base.rows(), drag.part);
    const bool exact = pointer.typed || pointer.snap || from_start;
    const bool ruled = (pointer.modifiers & NSEventModifierFlagShift) != 0U;
    const bool bypass = (pointer.modifiers & NSEventModifierFlagOption) != 0U;
    const bool geared = !exact && reader.row().frame_kind == rhino_frame_kind_facing;
    const bool grid = !exact && !bypass && drag.grid.has_value();
    const ON_3dPoint at = pointer.point.IsValid() ? pointer.point : drag.sampled;
    const ON_3dPoint aimed = !pointer.point.IsValid() ? drag.geared : grid ? drag.grid->snapped(at) : geared ? drag.geared + (at - drag.sampled) * gear_of(pointer.modifiers) : at;
    Resolution resolution = resolution_of(held);
    resolution.position = Drag_position{.pointer = at, .geared = aimed};
    resolution.snap = pointer.snap.transform([](const Snap_mark& mark) { return Held_snap{.at = mark.point, .name = ON_wString{RhinoApp().OsnapName(mark.mode)}}; });
    const std::span<double> requested = resolution.requested;
    const std::span<double> resolved = resolution.resolved;
    const bool precise = exact || grid;
    const auto sampled = [&] {
        const auto rolling = [&](const ON_3dPoint& place) {
            const ON_3dPoint pixel = reader.evaluation().screen * place;
            return viewport->MouseTrackballVector(ON_Round(pixel.x * reader.evaluation().dpi), ON_Round(pixel.y * reader.evaluation().dpi));
        };
        const bool rolls = !precise && viewport && std::ranges::any_of(motions, [](const rhino_motion& motion) { return motion.kind == rhino_motion_kind_rotate && std::popcount(motion.axes) > 1; });
        const Sample sample{
            .ray = pointer.ray,
            .trackball = rolls ? std::optional{std::array{rolling(drag.start), rolling(pointer.point)}} : std::nullopt,
            .transform = from_start,
            .constrained = pointer.snap.has_value() || drag.guide.constraint.visit(Overloaded{[](std::monostate) { return false; }, [](const auto&) { return true; }}),
            .snapped = precise,
            .reacquire = pointer.snap.has_value()
        };
        resolution.rails = drag.rail_candidates;
        const auto restore = boost::scope::make_scope_exit([&drag, before = std::exchange(drag.geared, aimed)] noexcept { drag.geared = before; });
        return invert(base, drag, sample, resolution.currents, requested, held.increments, drag.rail_candidates).transform([&drag] {
            return Sampled{.components = drag.order, .frames = drag.frames};
        });
    };
    const auto entered = [&](double value) -> std::expected<Sampled, values::Rhino_error> {
        requested[drag.primary] = value;
        return Sampled{.components = std::span<const std::uint32_t>{&drag.primary, 1U}, .frames = {}};
    };
    return (pointer.typed ? entered(*pointer.typed) : sampled()).and_then([&](const Sampled& walked) {
        const auto [components, frames] = walked;
        const auto in_frame = [&](std::uint32_t component) { return std::ranges::any_of(frames, [component](rhino_range frame) { return contains(frame, component); }); };
        std::ranges::for_each(components | std::views::filter(std::not_fn(in_frame)), [&](std::uint32_t component) {
            const Scale scale = scale_of(rows.components[component]);
            const ON_Interval limit = scale.side_of(requested[component]);
            const bool wraps = precise && scale.curve.kind == rhino_scale_curve_kind_periodic && scale.curve.parameter > 0.0 && std::isnormal(scale.curve.parameter);
            const double inside = wraps ? scale.wrapped(requested[component]) : std::clamp(requested[component], limit.Min(), limit.Max());
            resolved[component] = inside;
            const auto magnetic = [&] {
                const auto restore = boost::scope::make_scope_exit([&drag, before = std::exchange(drag.sampled, at)] noexcept { drag.sampled = before; });
                return attract(reader, base, drag, component, resolved, limit);
            };
            const auto pulled = precise || ruled || bypass ? std::nullopt : magnetic();
            const auto rounded = [&] {
                const bool numbered = discrete(format_of(*held.list, component));
                const bool adaptive = drag.guide.sets(rhino_drag_flags_ruler_snap);
                const bool free = drag.guide.sets(rhino_drag_flags_free_ruler);
                const auto ticks = !numbered && !bypass && (ruled || adaptive) ? tick_value_of(reader, component, inside, ruled) : std::nullopt;
                const double step = numbered || (!bypass && !free && !adaptive) ? increment_of(held.increments, component) : 0.0;
                return std::clamp(ticks.value_or(round_to(rows.components[component], step, inside, 0.0)), limit.Min(), limit.Max());
            };
            resolved[component] = precise ? inside : pulled ? pulled->value : rounded();
            std::ranges::for_each(pulled, [&](const Magnet& magnet) {
                const bool kept = drag.snap && drag.snap->magnet == magnet;
                resolution.snap = Held_snap{
                    .at = motion_xform_of(base, carriers_of(base.rows(), base.part()), resolved) * (drag.inverse * drag.start),
                    .name = kept ? drag.snap->name : name_of(reader, magnet, borrowed<const CRhinoDoc>(CRhinoDoc::FromRuntimeSerialNumber(held.document))),
                    .magnet = magnet
                };
            });
            resolution.clamped = resolution.clamped || (!wraps && !limit.Includes(requested[component]));
        });
        std::ranges::for_each(frames, [&](rhino_range frame) {
            const bool allowed = std::ranges::all_of(indices_of(frame), [&](std::uint32_t component) { return limit_of(rows, component, requested[component]).Includes(requested[component]); });
            std::ranges::copy(slice(allowed ? requested : resolution.currents, frame), slice(resolved, frame).begin());
            resolution.clamped = resolution.clamped || !allowed;
        });
        std::ranges::for_each(pointer.pressure, [&](double force) {
            const double fraction = std::clamp(force, 0.0, 1.0);
            auto pressable = indices_of(drag_of(rows, reader.part())->pressure) | std::views::filter([&rows](std::uint32_t component) { return !is_locked(rows, component); });
            std::ranges::for_each(pressable, [&](std::uint32_t component) {
                std::ranges::for_each(scale_of(rows.components[component]).value_at(fraction), [&](double value) {
                    resolved[component] = value;
                    requested[component] = value;
                });
            });
        });
        return apply_resolution(reader, held, drag.primary, std::move(resolution), pointer.at);
    });
}

auto assign_joined(const Reader& reader, Holding& held, std::uint32_t component, double value, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    const ON_Interval limit = limit_of(reader.rows(), component, value);
    Resolution resolution = resolution_of(held);
    resolution.requested[component] = value;
    resolution.resolved[component] = std::clamp(value, limit.Min(), limit.Max());
    resolution.clamped = !limit.Includes(value);
    return apply_resolution(reader, held, component, std::move(resolution), now);
}

auto assign_alone(Holding& held, std::uint32_t component, double value, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    held.authority->at = now;
    List& list = *held.list;
    const ON_Interval limit = limit_of(*list.rows, component, value);
    std::array accepted{std::clamp(value, limit.Min(), limit.Max())};
    return resolve(held, std::array{component}, std::array{value}, accepted).transform([&] {
        const bool stepped = !limit.Includes(value) || crosses_step(*list.rows, component, list.values[component].current, accepted.front());
        track(list, component, accepted.front(), value);
        held.lowering.mark(now, *held.accepted, held.authority);
        feel({{.encoded = NSHapticFeedbackPatternLevelChange, .decoded = stepped}});
    });
}

}

auto move(Holding& held, const CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<void, values::Rhino_error> {
    const auto port = viewport.ViewportId();
    const auto serial = viewport.RuntimeSerialNumber();
    const bool admitted = held.authority->active() && held.drag && viewport.DocumentRuntimeSerialNumber() == held.document;
    return values::require(admitted, values::Rhino_error::declined)
        .and_then([&] {
            const Drag& drag = *held.drag;
            const auto origin = held.authority->contact.origin.flags;
            const bool world = magic_enum::enum_flags_test(origin, rhino_display_pointer_flags_world) && !magic_enum::enum_flags_test(origin, rhino_display_pointer_flags_source);
            const bool portable = !drag.pull && drag.guide.sets(rhino_drag_flags_portable) && world;
            const bool serves = drag.guide.viewport == serial || (portable && magic_enum::enum_flags_test(presentation(*held.list, viewport).flags, rhino_display_presentation_flags_live));
            return values::require(serves, values::Rhino_error::declined);
        })
        .and_then([&] {
            const Drag& drag = *held.drag;
            record(held, viewport, pointer);
            const auto sample_version = held.authority->sample_version;
            const auto scrubbed = [&] {
                return values::present(held.part(), values::Rhino_error::declined).and_then([&](std::uint32_t part) {
                    const auto contact = *contact_of(held);
                    const double dpi = (contact.origin.flags & rhino_display_pointer_flags_dpi) != 0U ? contact.origin.dpi : 1.0;
                    const ON_2dVector axis = drag.pull->IsTiny() ? ON_2dVector::XAxis : *drag.pull;
                    return scrub(*held.list, part, drag.initials[drag.primary], (pointer.screen - drag.screen) / dpi, axis, viewport, contact);
                });
            };
            const auto sample = [&] {
                return drag.pull && !pointer.typed && !pointer.snap ? scrubbed().transform([](double value) static { return std::optional{value}; })
                                                                    : std::expected<std::optional<double>, values::Rhino_error>{pointer.typed};
            };
            const auto fresh = [&](std::optional<double> typed) {
                return values::require(held.authority->active() && held.authority->sample_version == sample_version, values::Rhino_error::declined).transform([typed] { return typed; });
            };
            return sample().and_then(fresh).and_then([&](std::optional<double> typed) {
                return values::build_from(
                    [&](std::uint32_t part, const CRhinoViewport& current) {
                        const Rows& rows = *held.list->rows;
                        const bool scoped = drag_of(rows, part) && belongs_to(rows.parts[part], port);
                        return values::require(scoped, values::Rhino_error::declined).and_then([&] { return evaluation_at(*held.list, current, pointer.at); }).and_then([&](Evaluation& evaluation) {
                            Pointer resolved = pointer;
                            resolved.typed = typed;
                            held.viewport = port;
                            return follow_motion(Reader{*held.list, evaluation, part}, held, resolved, current);
                        });
                    },
                    values::present(held.part(), values::Rhino_error::declined),
                    values::present(CRhinoViewport::FromRuntimeSerialNumber(serial), values::Rhino_error::declined));
            });
        });
}

auto apply_move(Holding& held, const CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<ON_Xform, values::Rhino_error> {
    return move(held, viewport, pointer).transform([&] {
        const Reader base{held.drag->base.snapshot, held.drag->base.evaluation, held.drag->part};
        const auto currents = std::span{held.drag->workspace}.first(held.drag->initials.size());
        return ON_Xform{motion_xform_of(base, carriers_of(base.rows(), base.part()), currents) * held.drag->inverse};
    });
}

auto apply_move(Holding& held, const ON_Xform& from_start, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return values::present(held.drag ? held.part() : std::nullopt, values::Rhino_error::declined).and_then([&](std::uint32_t part) {
        const ON_3dPoint point = from_start * held.drag->start;
        return values::require(from_start.IsValid() && point.IsValid(), values::Rhino_error::invalid).and_then([&] {
            return follow_motion(Reader{*held.list, viewless(*held.list, now), part}, held, Pointer{.point = point, .at = now}, std::nullopt, from_start);
        });
    });
}

auto apply_move(Holding& held, std::uint32_t component, double value, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return values::require(held.authority->active() && held.increments.contains(component) && !is_locked(*held.list->rows, component), values::Rhino_error::declined)
        .and_then([value] { return values::valid(value); })
        .and_then([&](double accepted) -> std::expected<void, values::Rhino_error> {
            const auto assign = [&](std::uint32_t part) { return assign_joined(Reader{*held.list, viewless(*held.list, now), part}, held, component, accepted, now); };
            return held.drag ? values::present(held.part(), values::Rhino_error::declined).and_then(assign) : assign_alone(held, component, accepted, now);
        });
}

auto apply_move(Holding& held, rhino_range columns, std::span<const double> requested, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    const auto& rows = *held.list->rows;
    return values::require(holds(rows.components.size(), columns) && columns.count == requested.size() && !requested.empty(), values::Rhino_error::out_of_range)
        .and_then([&] { return values::present(held.drag ? held.part() : std::nullopt, values::Rhino_error::declined); })
        .and_then([&](std::uint32_t part) {
            auto touched = held.drag->frames | std::views::filter([columns](rhino_range frame) { return contains(frame, columns.first) || contains(columns, frame.first); });
            const bool frame = !touched.empty();
            const bool complete = std::ranges::all_of(touched, [columns](rhino_range island) { return contains(columns, island.first) && contains(columns, island.first + island.count - 1U); });
            const auto valid = [&](std::uint32_t column, double value) {
                const bool within = !is_locked(rows, column) && limit_of(rows, column, value).Includes(value);
                return held.increments.contains(column) && ON_IsValid(value) && (!frame || within);
            };
            const auto cells = indices_of(columns);
            const auto writable = [&](std::uint32_t column) { return !is_locked(rows, column); };
            return values::require(
                complete && std::ranges::any_of(cells, writable) && std::ranges::all_of(std::views::zip_transform(valid, cells, requested), std::identity{}), values::Rhino_error::declined)
                .and_then([&] {
                    Resolution resolution = resolution_of(held);
                    std::ranges::for_each(cells | std::views::filter(writable), [&](std::uint32_t column) {
                        const double value = requested[column - columns.first];
                        const ON_Interval limit = limit_of(rows, column, value);
                        resolution.requested[column] = value;
                        resolution.resolved[column] = std::clamp(value, limit.Min(), limit.Max());
                        resolution.clamped = resolution.clamped || !limit.Includes(value);
                    });
                    const auto original = held.drag->primary;
                    const std::uint32_t primary = contains(columns, original) && writable(original) ? original : *std::ranges::find_if(cells, writable);
                    return apply_resolution(Reader{*held.list, viewless(*held.list, now), part}, held, primary, std::move(resolution), now);
                });
        });
}

// --- [ENDING]

namespace {

auto writable_columns(const Holding& held) {
    return held.increments.keys() | std::views::filter([&held](std::uint32_t column) {
        return !is_locked(*held.list->rows, column) && !held.list->values[column].external && (!held.authority || !held.authority->superseded_columns.contains(column));
    });
}

auto sample_of(const List& list, std::ranges::input_range auto&& columns) -> Edit_sample {
    auto components = std::forward<decltype(columns)>(columns) | std::ranges::to<std::vector>();
    auto requested = components | std::views::transform([&](std::uint32_t component) { return list.values[component].requested; }) | std::ranges::to<std::vector>();
    auto values = components | std::views::transform([&](std::uint32_t component) { return list.values[component].current; }) | std::ranges::to<std::vector>();
    return {.components = std::move(components), .requested = std::move(requested), .values = std::move(values), .contact = {}};
}

auto terminal(const Holding& held, rhino_display_event_kind kind, std::optional<void*&> replacement = {}) -> Event {
    auto contact = contact_of(held);
    std::ranges::for_each(contact, [&](rhino_display_contact& ended) {
        ended.sampled = held.accepted.and_then(&Edit_sample::contact).transform([](const rhino_display_contact& sample) static { return sample.sampled; }).value_or(ended.sampled);
    });
    return {
        .replacement = replacement,
        .object = {.document = held.document, .id = {}},
        .kind = kind,
        .viewport = contact ? std::bit_cast<ON_UUID>(contact->sampled.viewport) : held.viewport,
        .part = held.part(),
        .contact = contact
    };
}

auto owns(const Holding& held) -> bool { return !held.authority || held.authority->active(); }

auto clear_press(Holding& held, Clock::time_point now) -> void {
    std::ranges::for_each(borrowed(held.authority.get()), &Authority::finish);
    const auto part = held.part();
    held.lowering.stop();
    const auto released = held.list->interaction.held(held.authority ? held.authority->contact.hold : 0U).and_then([&](std::uint32_t pressed) {
        auto next = held.list->interaction;
        next.pressed.reset();
        const bool owned = pressed == part && (!held.authority || !held.authority->superseded_press);
        return owned ? std::optional{next} : std::nullopt;
    });
    std::ranges::for_each(released, [&](const Interaction& next) { enter(*held.list, next, now); });
}

}

auto resolve(Holding& held, std::span<const std::uint32_t> components, std::span<const double> requested, std::span<double> resolved) -> std::expected<void, values::Rhino_error> {
    auto authority = held.authority;
    return values::require(owns(held), values::Rhino_error::declined).and_then([&] {
        const auto version = authority ? ++authority->sample_version : 0U;
        const auto rows = held.list->rows;
        Edit_sample sample{
            .components = components | std::ranges::to<std::vector>(),
            .requested = requested | std::ranges::to<std::vector>(),
            .values = resolved | std::ranges::to<std::vector>(),
            .contact = contact_of(held)
        };
        const Event event{.object = {.document = held.document, .id = {}}, .kind = rhino_display_event_kind_resolving, .part = held.part()};
        return raise(*held.list, event, sample, resolved)
            .and_then([&] {
                const bool current = owns(held) && held.list->rows == rows && (!authority || authority->sample_version == version);
                return values::require(current, values::Rhino_error::declined);
            })
            .and_then([&] { return values::require(std::ranges::all_of(resolved, [](double value) static { return ON_IsValid(value); }), values::Rhino_error::invalid); })
            .transform([&] {
                std::ranges::copy(resolved, sample.values.begin());
                held.accepted = std::move(sample);
            });
    });
}

auto Cancel_hold::operator()(Holding* _Nonnull held) const noexcept -> void {
    const std::unique_ptr<Holding> owned{held};
    values::contain([&] {
        const auto now = owned->authority ? owned->authority->at : owned->list->sampled_at;
        auto& list = *owned->list;
        const auto columns = writable_columns(*owned) | std::ranges::to<std::vector>();
        const auto event = terminal(*owned, rhino_display_event_kind_canceled);
        restore(list, columns);
        clear_press(*owned, now);
        notify(list, event, borrowed<const Edit_sample>(owned->accepted ? &*owned->accepted : nullptr));
        settle(list, now);
        redraw(list);
    });
}

auto drop(Hold held, Clock::time_point now, std::optional<void*&> replacement) -> std::expected<void, values::Rhino_error> {
    return values::require(owns(*held), values::Rhino_error::declined).and_then([&] {
        const std::unique_ptr<Holding> owned{held.release()};
        auto& list = *owned->list;
        return list.read(now, [&] {
            const auto event = terminal(*owned, rhino_display_event_kind_dropped, replacement);
            const auto sample = owned->accepted ? std::move(*owned->accepted) : sample_of(list, writable_columns(*owned));
            const auto rows = list.rows;
            const auto retained = sample.components | std::views::transform([&](std::uint32_t column) { return list.values[column]; }) | std::ranges::to<std::vector>();
            clear_press(*owned, now);
            const auto outcome = raise(list, event, sample);
            const auto preserved = [&](const auto& column) {
                const auto& [index, before] = column;
                const auto& current = list.values[index];
                return (!owned->authority || !owned->authority->superseded_columns.contains(index)) && current.changed == before.changed && current.external == before.external
                       && identical(current.current, before.current) && identical(current.initial, before.initial) && identical(current.requested, before.requested)
                       && identical(current.from, before.from);
            };
            const auto unchanged = [&] {
                return std::views::zip(sample.components, retained) | std::views::filter(preserved) | std::views::transform([](const auto& column) {
                    return std::get<0>(column);
                }) | std::ranges::to<std::vector>();
            };
            const auto columns = list.rows == rows ? unchanged() : std::vector<std::uint32_t>{};
            outcome ? freeze(list, columns) : restore(list, columns);
            settle(list, now);
            redraw(list);
            return outcome;
        });
    });
}

auto dismiss(Hold held, Clock::time_point now) -> void {
    const std::unique_ptr<Holding> owned{held.release()};
    std::ranges::for_each(borrowed(owned.get()), [now](Holding& ended) {
        clear_press(ended, now);
        settle(*ended.list, now);
        redraw(*ended.list);
    });
}

}
