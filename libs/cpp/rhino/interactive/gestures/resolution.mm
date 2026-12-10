#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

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
#include <functional>
#include <iterator>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"
#include "rhino/interactive/gestures/drags.hpp"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"

namespace rasm::rhino::input {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Pull {
    double value;
    double distance;
    std::optional<std::uint32_t> ruler;
};

struct Magnet {
    double value;
    ON_wString name;
};

struct Resolution {
    std::vector<double> initials;
    std::vector<double> currents;
    std::vector<double> requested = currents;
    std::vector<double> resolved = currents;
    std::optional<Capture> capture{};
    std::uint32_t primary;
    bool clamped{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

auto currents_of(const scene::List& list, const Hold& held) -> std::vector<double> {
    std::vector<double> currents = scene::values_of(held.drag->base.snapshot, &scene::Value::current);
    for (const std::uint32_t component : std::array{std::span{held.increments.keys()}, std::span{held.drag->carried}} | std::views::join) {
        currents[component] = list.values[component].current;
    }
    return currents;
}

// --- [VIEWS]

auto evaluation_at(scene::List& list, const CRhinoViewport& viewport, scene::Clock::time_point now) -> std::expected<std::reference_wrapper<scene::Evaluation>, Refusal> {
    return require(list.evaluation(viewport.RuntimeSerialNumber()).has_value(), Refusal::declined)
        .and_then([&viewport] { return present(viewport.DisplayPipeline(), Refusal::declined); })
        .transform([&list, now](CRhinoDisplayPipeline& pipeline) { return std::ref(scene::evaluation_of(list, pipeline, now)); });
}

// --- [LIMITS]

auto limit_of(const scene::List& list, scene::Evaluation& evaluation, const Hold& held, std::uint32_t component) -> ON_Interval {
    const scene::Rows& rows = *list.rows;
    return held.drag
        .and_then([&](const Drag& drag) {
            const scene::Reader reader{list, evaluation, drag.part};
            const std::span<const rasm_rhino_scalar> limits = scene::drag_slice(rows, drag.part, rows.scalars, &rasm_rhino_drag::limits);
            const auto found = std::ranges::find(drag.order, component);
            const auto pair = 2U * static_cast<std::size_t>(std::ranges::distance(drag.order.begin(), found));
            return found != drag.order.end() && pair < limits.size() ? std::optional{ON_Interval{evaluate(reader, limits[pair]), evaluate(reader, limits[pair + 1U])}} : std::nullopt;
        })
        .value_or(std::bit_cast<ON_Interval>(rows.components[component].range));
}

auto steps_of(const rasm_rhino_component& component, double increment, double value) -> std::optional<double> {
    const bool logarithmic = magic_enum::enum_flags_test(component.flags, rasm_rhino_component_flags_logarithmic);
    const double steps = logarithmic ? std::log(value / component.origin) / std::log(increment) : (value - component.origin) / increment;
    return std::isfinite(increment) && increment > (logarithmic ? 1.0 : 0.0) && std::isfinite(steps) ? std::optional{steps} : std::nullopt;
}

auto round_to(const rasm_rhino_component& component, double increment, double value, double steps) -> double {
    return steps_of(component, increment, value)
        .transform([&component, increment, steps](double held) {
            const double count = std::round(held + steps);
            return magic_enum::enum_flags_test(component.flags, rasm_rhino_component_flags_logarithmic) ? component.origin * std::pow(increment, count) : component.origin + (count * increment);
        })
        .value_or(value);
}

// --- [MAGNETS]

auto ruler_label(const scene::Reader& reader, std::uint32_t primitive, double value, std::optional<const CRhinoDoc&> document) -> std::optional<ON_wString> {
    const scene::Rows& rows = reader.rows();
    const std::optional<const rasm_rhino_ruler&> maybe_ruler = ruler_at(rows, primitive);
    if (!maybe_ruler) {
        return std::nullopt;
    }
    const rasm_rhino_ruler& ruler = *maybe_ruler;
    for (const rasm_rhino_graduation& graduation : scene::slice(rows.graduations, ruler.graduations) | std::views::reverse) {
        const std::span<const rasm_rhino_scalar> marks = scene::slice(rows.scalars, graduation.marks);
        const auto marked = std::ranges::find_if(marks, [&](const rasm_rhino_scalar& mark) { return scene::equal(evaluate(reader, mark), value); });
        const std::optional<double> tick = !marks.empty() ? (marked == marks.end() ? std::nullopt : std::optional{static_cast<double>(std::ranges::distance(marks.begin(), marked))})
                                           : scene::equal(std::remainder(value, graduation.step), 0.0)
                                               ? std::optional{std::round((value - evaluate(reader, rows.rails[ruler.rail].from)) / graduation.step)}
                                               : std::nullopt;
        if (tick) {
            return scene::tick_label_of(reader.list(), graduation, value, *tick, document);
        }
    }
    return std::nullopt;
}

auto attract(const scene::Reader& reader,
             const scene::Reader& base,
             std::uint32_t component,
             std::span<double> trial,
             const ON_Interval& limit,
             const ON_3dPoint& pointer,
             const ON_3dPoint& anchor,
             std::optional<const CRhinoDoc&> document) -> std::optional<Magnet> {
    const scene::Rows& rows = reader.rows();
    const ON_Xform& gauge = gauge_of(reader);
    const ON_3dPoint at{ON_2dPoint{gauge * pointer}};
    const double pickbox_radius = style_of(reader, reader.row().style).pickbox_radius;
    const auto seen = [&](double value) {
        trial[component] = value;
        return ON_2dPoint{gauge * (placement_of(base, trial) * anchor)};
    };
    const ON_2dPoint asked = seen(trial[component]);
    const auto nearer = [&](const std::optional<Pull>& best, double value, std::optional<std::uint32_t> ruler) {
        const std::optional<double> distance = limit.Includes(value) ? std::optional{seen(value).DistanceTo(asked)} : std::nullopt;
        return distance && *distance <= pickbox_radius && (!best || *distance < best->distance) ? std::optional{Pull{.value = value, .distance = *distance, .ruler = ruler}} : best;
    };
    const std::optional<Pull> snapped = std::ranges::fold_left(scene::drag_slice(rows, reader.part(), rows.scalars, &rasm_rhino_drag::snaps),
                                                               std::optional<Pull>{},
                                                               [&](const std::optional<Pull>& best, const rasm_rhino_scalar& snap) { return nearer(best, evaluate(reader, snap), std::nullopt); });
    const std::optional<Pull> rested =
        std::ranges::fold_left(rest_of(reader.list(), component), snapped, [&](const std::optional<Pull>& best, double rest) { return nearer(best, rest, std::nullopt); });
    return std::ranges::fold_left(
               rulers_of(rows, reader.part(), component) | std::views::filter([&](std::uint32_t primitive) {
                   const ON_Xform placed = gauge * reader.at(rows.owners[primitive]).placement().sized;
                   const std::optional<const rasm_rhino_ruler&> ruler = ruler_at(rows, primitive);
                   return ruler && magic_enum::enum_flags_test(ruler->flags, rasm_rhino_ruler_flags_snaps) && std::ranges::any_of(reader.cache(primitive).marks.lines, [&](const ON_Line& line) {
                              return ON_Line{ON_2dPoint{placed * line.from}, ON_2dPoint{placed * line.to}}.MinimumDistanceTo(at) <= pickbox_radius;
                          });
               }),
               rested,
               [&](const std::optional<Pull>& best, std::uint32_t primitive) {
                   return std::ranges::fold_left(reader.cache(primitive).marks.values, best, [&](const std::optional<Pull>& nearest, double value) { return nearer(nearest, value, primitive); });
               })
        .transform([&](const Pull& pull) {
            const std::optional<ON_wString> label = pull.ruler.and_then([&](std::uint32_t primitive) { return ruler_label(reader.at(rows.owners[primitive]), primitive, pull.value, document); });
            return Magnet{.value = pull.value, .name = label ? *label : scene::format(reader.list(), rows.formats[rows.components[component].format], pull.value, document)};
        });
}

// --- [RESOLUTION]

auto joined(const scene::List& list, scene::Evaluation& evaluation, const Hold& held, Resolution resolution) -> Resolution {
    if (!held.drag) {
        return resolution;
    }
    const Drag& drag = *held.drag;
    const scene::Rows& rows = *list.rows;
    const scene::Reader reader{list, evaluation, drag.part};
    const std::vector<std::uint32_t> members = scene::drag_slice(rows, drag.part, rows.joins, &rasm_rhino_drag::joins)
                                               | std::views::filter([&](const rasm_rhino_join& join) {
                                                     return !scene::is_locked(rows, join.component) && !std::ranges::contains(drag.order, join.component)
                                                            && !std::ranges::contains(drag.carried, join.component) && scene::equal(evaluate(reader, join.when), 1.0);
                                                 })
                                               | std::views::transform(&rasm_rhino_join::component)
                                               | std::ranges::to<std::vector>();
    if (members.empty()) {
        return resolution;
    }
    const std::vector<double>& initials = resolution.initials;
    const ON_Interval own = limit_of(list, evaluation, held, resolution.primary);
    const double origin = initials[resolution.primary];
    const std::optional<ON_Interval> window =
        std::ranges::fold_left(members, std::optional{ON_Interval{own.Min() - origin, own.Max() - origin}}, [&](std::optional<ON_Interval> shared, std::uint32_t component) {
            const auto range = std::bit_cast<ON_Interval>(rows.components[component].range);
            return shared.and_then(
                [&](ON_Interval open) { return open.Intersection(ON_Interval{range.Min() - initials[component], range.Max() - initials[component]}) ? std::optional{open} : std::nullopt; });
        });
    const double asked = resolution.resolved[resolution.primary] - origin;
    const double delta = window ? std::clamp(asked, window->Min(), window->Max()) : 0.0;
    if (!window || !window->Includes(asked)) {
        resolution.resolved[resolution.primary] = origin + delta;
    }
    for (const std::uint32_t component : members) {
        resolution.resolved[component] = initials[component] + delta;
    }
    return resolution;
}

auto apply_resolution(scene::List& list, Hold& held, Resolution resolution, scene::Clock::time_point now) -> void {
    const scene::Rows& rows = *list.rows;
    for (const std::uint32_t component : held.increments.keys() | std::views::filter([&rows](std::uint32_t written) { return !scene::is_locked(rows, written); })) {
        const bool asked = component == resolution.primary || (held.drag && std::ranges::contains(held.drag->order, component));
        scene::track(list, component, resolution.resolved[component], (asked ? resolution.requested : resolution.resolved)[component]);
    }
    const auto step = [&rows](std::uint32_t component, double value) {
        const rasm_rhino_component& row = rows.components[component];
        return steps_of(row, row.increment, value).transform([](double count) { return std::lround(count); }).value_or(std::lround(value));
    };
    const id<NSHapticFeedbackPerformer> performer = NSHapticFeedbackManager.defaultPerformer;
    if (held.drag && resolution.capture && (!held.drag->capture || held.drag->capture->name != resolution.capture->name)) {
        [performer performFeedbackPattern:NSHapticFeedbackPatternAlignment performanceTime:NSHapticFeedbackPerformanceTimeDefault];
    }
    if ((resolution.clamped && !(held.drag && held.drag->clamped)) || std::ranges::any_of(held.increments.keys(), [&](std::uint32_t component) {
            const rasm_rhino_format& format = rows.formats[rows.components[component].format];
            return (format.kind == rasm_rhino_format_kind_item || (format.kind == rasm_rhino_format_kind_number && format.digits == 0))
                   && step(component, resolution.currents[component]) != step(component, resolution.resolved[component]);
        })) {
        [performer performFeedbackPattern:NSHapticFeedbackPatternLevelChange performanceTime:NSHapticFeedbackPerformanceTimeDefault];
    }
    if (held.drag) {
        held.drag->capture = std::move(resolution.capture);
        held.drag->clamped = resolution.clamped;
    }
    held.lowering.mark(now);
}

auto follow_pointer(scene::List& list, scene::Evaluation& evaluation, Hold& held, const CRhinoViewport& viewport, const Pointer& pointer) -> void {
    Drag& drag = *held.drag;
    const scene::Rows& rows = *list.rows;
    const scene::Reader reader{list, evaluation, drag.part};
    const scene::Reader base{drag.base.snapshot, drag.base.evaluation, drag.part};
    const rasm_rhino_part& row = reader.row();
    const std::optional<const CRhinoDoc&> document = borrowed<const CRhinoDoc>(CRhinoDoc::FromRuntimeSerialNumber(held.document));
    const ON_3dPoint point = pointer.snap.transform([&](const CRhinoSnapEvent& event) { return closest(drag.settings, event.m_snap___point, viewport); }).value_or(pointer.point);
    const auto rolling = [&viewport, &evaluation](const ON_3dPoint& place) {
        const ON_3dPoint pixel = evaluation.screen * place;
        return viewport.MouseTrackballVector(static_cast<int>(std::lround(pixel.x * evaluation.dpi)), static_cast<int>(std::lround(pixel.y * evaluation.dpi)));
    };
    const std::optional<std::array<ON_3dVector, 2>> trackball = row.frame_kind == rasm_rhino_frame_kind_screen ? std::nullopt : std::optional{std::array{rolling(drag.sampled), rolling(point)}};
    drag.geared = row.frame_kind == rasm_rhino_frame_kind_screen || row.frame_kind == rasm_rhino_frame_kind_facing ? drag.geared + ((point - drag.sampled) * gear_of(pointer.modifiers)) : point;
    drag.sampled = point;
    Resolution resolution{
        .initials = scene::values_of(drag.base.snapshot, &scene::Value::current),
        .currents = currents_of(list, held),
        .capture = pointer.snap.transform([&](const CRhinoSnapEvent& event) { return Capture{.at = point, .name = ON_wString{RhinoApp().OsnapName(event.m_snap_mode)}}; }),
        .primary = row.step.count != 0U ? row.step.first
                   : drag.order.empty() ? held.increments.keys().front()
                                        : drag.order.front(),
    };
    if (pointer.typed) {
        resolution.requested[resolution.primary] = *pointer.typed;
    } else {
        resolution.requested =
            invert(base, Sample{.pointer = drag.geared, .start = drag.start, .base = drag.settings.base, .ray = pointer.ray, .trackball = trackball}, resolution.initials, resolution.currents);
    }
    const ON_3dPoint anchor = placement_of(base, resolution.initials).Inverse() * drag.start;
    for (const std::uint32_t component : pointer.typed ? std::span<const std::uint32_t>{&resolution.primary, 1U} : std::span<const std::uint32_t>{drag.order}) {
        const ON_Interval limit = limit_of(list, evaluation, held, component);
        const double asked = resolution.requested[component];
        const double inside = std::clamp(asked, limit.Min(), limit.Max());
        resolution.clamped = resolution.clamped || !limit.Includes(asked);
        resolution.resolved[component] = inside;
        if (pointer.typed || pointer.snap) {
            continue;
        }
        const std::optional<Magnet> pulled = attract(reader, base, component, resolution.resolved, limit, point, anchor, document);
        resolution.resolved[component] = pulled ? pulled->value : std::clamp(round_to(rows.components[component], held.increments.find(component)->second, inside, 0.0), limit.Min(), limit.Max());
        if (pulled) {
            resolution.capture = Capture{.at = placement_of(base, resolution.resolved) * anchor, .name = pulled->name};
        }
    }
    const rasm_rhino_range pressure = scene::drag_of(rows, drag.part)->pressure;
    const std::optional<double> pressed = pressure.count == 0U || scene::is_locked(rows, pressure.first)
                                              ? std::nullopt
                                              : pointer.pressure.and_then([&](double force) { return scene::value_at(rows.components[pressure.first], std::clamp(force, 0.0, 1.0)); });
    if (pressed) {
        resolution.resolved[pressure.first] = *pressed;
        resolution.requested[pressure.first] = *pressed;
    }
    apply_resolution(list, held, joined(list, evaluation, held, std::move(resolution)), pointer.at);
}

auto pointer_evaluation(scene::List& list, const Hold& held, const CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<std::reference_wrapper<scene::Evaluation>, Refusal> {
    return require(scene::drag_of(*list.rows, held.part()).has_value(), Refusal::declined).and_then([&] { return evaluation_at(list, viewport, pointer.at); });
}

auto require_hold(const scene::Rows& rows, const Hold& held, std::uint32_t component) -> std::expected<void, Refusal> {
    return require(held.increments.contains(component) && !scene::is_locked(rows, component), Refusal::declined);
}

auto assign(scene::List& list, scene::Evaluation& evaluation, Hold& held, std::uint32_t component, double value, scene::Clock::time_point now) -> void {
    const ON_Interval limit = limit_of(list, evaluation, held, component);
    Resolution resolution{
        .initials = scene::values_of(list, &scene::Value::initial),
        .currents = scene::values_of(list, &scene::Value::current),
        .primary = component,
        .clamped = !limit.Includes(value),
    };
    resolution.requested[component] = value;
    resolution.resolved[component] = std::clamp(value, limit.Min(), limit.Max());
    apply_resolution(list, held, joined(list, evaluation, held, std::move(resolution)), now);
}

}

// --- [VALUES]

auto press(const std::shared_ptr<scene::List>& list, std::uint32_t part, const CRhinoViewport& viewport, const Pointer& pointer, std::uint32_t document) -> std::expected<Hold, Refusal> {
    scene::List& target = *list;
    const scene::Rows& rows = *target.rows;
    if (part >= rows.parts.size()) {
        return std::unexpected{Refusal::out_of_range};
    }
    const rasm_rhino_part& row = rows.parts[part];
    std::vector<std::uint32_t> components;
    std::ranges::set_union(rows.facts[part].writes, scene::indices_of(row.step), std::back_inserter(components));
    return require(!magic_enum::enum_flags_test(row.flags, rasm_rhino_part_flags_disabled) && !magic_enum::enum_flags_test(rows.presence, rasm_rhino_presence_flags_disabled)
                       && !std::ranges::all_of(components, [&rows](std::uint32_t component) { return scene::is_locked(rows, component); }),
                   Refusal::declined)
        .and_then([&] { return evaluation_at(target, viewport, pointer.at); })
        .and_then([&](scene::Evaluation& evaluation) {
            const scene::Reader reader{target, evaluation, part};
            const ON_Xform motions = outer_of(reader, scene::values_of(target, &scene::Value::current));
            return settings_of(reader, motions * framing_of(reader), motions, pointer.point, document).transform([&](Settings settings) {
                std::flat_map<std::uint32_t, double> increments = components
                                                                  | std::views::transform([&](std::uint32_t component) { return std::pair{component, increment_of(reader, component)}; })
                                                                  | std::ranges::to<std::flat_map<std::uint32_t, double>>();
                scene::Drag_base base = scene::base_of(target, evaluation);
                std::vector<std::uint32_t> order = scene::drag_slice(rows, part, rows.motions, &rasm_rhino_drag::motions)
                                                   | std::views::transform([](const rasm_rhino_motion& motion) { return scene::indices_of(motion.components); })
                                                   | std::views::join
                                                   | std::ranges::to<std::vector>();
                Lowering lowering{list};
                scene::hold(target);
                scene::enter(target,
                             scene::Interaction{
                                 .hovered = target.interaction.hovered,
                                 .pressed = scene::Press{.part = part, .faulted = false},
                                 .focused = target.interaction.focused,
                                 .modifiers = pointer.modifiers,
                             },
                             pointer.at);
                return Hold{
                    .lowering = std::move(lowering),
                    .increments = std::move(increments),
                    .drag =
                        Drag{
                            .settings = std::move(settings),
                            .base = std::move(base),
                            .order = std::move(order),
                            .start = pointer.point,
                            .sampled = pointer.point,
                            .geared = pointer.point,
                            .part = part,
                        },
                    .document = document,
                };
            });
        });
}

auto press(const std::shared_ptr<scene::List>& list, std::span<const std::uint32_t> components, std::uint32_t document) -> std::expected<Hold, Refusal> {
    const scene::Rows& rows = *list->rows;
    return require(std::ranges::all_of(components, [&rows](std::uint32_t component) { return component < rows.components.size(); }), Refusal::out_of_range)
        .and_then([&] { return require(!std::ranges::all_of(components, [&rows](std::uint32_t component) { return scene::is_locked(rows, component); }), Refusal::declined); })
        .transform([&] {
            std::flat_map<std::uint32_t, double> increments = components
                                                              | std::views::transform([&rows](std::uint32_t component) { return std::pair{component, rows.components[component].increment}; })
                                                              | std::ranges::to<std::flat_map<std::uint32_t, double>>();
            Lowering lowering{list};
            scene::hold(*list);
            return Hold{
                .lowering = std::move(lowering),
                .increments = std::move(increments),
                .document = document,
            };
        });
}

auto move(scene::List& list, Hold& held, const CRhinoViewport& viewport, const Pointer& pointer) -> void {
    if (const std::expected<std::reference_wrapper<scene::Evaluation>, Refusal> evaluation = pointer_evaluation(list, held, viewport, pointer)) {
        follow_pointer(list, *evaluation, held, viewport, pointer);
    }
}

auto apply_move(scene::List& list, Hold& held, const CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<ON_Xform, Refusal> {
    return pointer_evaluation(list, held, viewport, pointer).transform([&](scene::Evaluation& evaluation) {
        follow_pointer(list, evaluation, held, viewport, pointer);
        const scene::Reader base{held.drag->base.snapshot, held.drag->base.evaluation, held.drag->part};
        return ON_Xform{placement_of(base, currents_of(list, held)) * placement_of(base, scene::values_of(held.drag->base.snapshot, &scene::Value::current)).Inverse()};
    });
}

auto move(scene::List& list, Hold& held, std::uint32_t component, double value, scene::Clock::time_point now) -> void {
    if (require_hold(*list.rows, held, component)) {
        assign(list, scene::viewless(list, now), held, component, value, now);
    }
}

auto apply_move(scene::List& list, Hold& held, std::uint32_t component, double value, scene::Clock::time_point now) -> std::expected<void, Refusal> {
    return require_hold(*list.rows, held, component).transform([&] { assign(list, scene::viewless(list, now), held, component, value, now); });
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

}
