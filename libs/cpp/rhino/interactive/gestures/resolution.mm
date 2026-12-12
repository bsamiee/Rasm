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
    std::optional<Located_ruler> ruler;
};

struct Magnet {
    double value;
    ON_wString name;
};

struct Resolution {
    std::span<const double> initials;
    std::span<const double> currents;
    std::span<double> requested;
    std::span<double> resolved;
    std::optional<Capture> capture{};
    std::uint32_t primary;
    bool clamped{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

auto currents_of(const scene::List& list, const Hold& held, std::span<double> currents) -> void {
    std::ranges::copy(held.drag->initials, currents.begin());
    std::ranges::for_each(
        std::array{std::span{held.increments.keys()}, std::span{held.drag->carried}} | std::views::join, [&](std::uint32_t component) { currents[component] = list.values[component].current; });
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
        return marks.empty() ? (scene::equal(std::remainder(value, graduation.step), 0.0) ? std::optional{tick()} : std::nullopt) : marked();
    };
    const auto label = [&](const rasm_rhino_graduation& graduation) {
        return index_of(graduation).transform([&](double index) { return scene::tick_label_of(rows, graduation, value, index, document); });
    };
    auto labels = scene::slice(rows.graduations, ruler.graduations) | std::views::reverse | std::views::transform(label) | std::views::join;
    const auto match = labels.begin();
    return match == labels.end() ? std::nullopt : std::optional{*match};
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
    const auto nearer = [&](const std::optional<Pull>& best, double value, std::optional<Located_ruler> ruler) {
        const std::optional<double> distance = limit.Includes(value) ? std::optional{seen(value).DistanceTo(asked)} : std::nullopt;
        return distance && *distance <= pickbox_radius && (!best || *distance < best->distance) ? std::optional{Pull{.value = value, .distance = *distance, .ruler = ruler}} : best;
    };
    const std::optional<Pull> snapped = std::ranges::fold_left(scene::drag_slice(rows, reader.part(), rows.scalars, &rasm_rhino_drag::snaps),
        std::optional<Pull>{},
        [&](const std::optional<Pull>& best, const rasm_rhino_scalar& snap) { return nearer(best, evaluate(reader, snap), std::nullopt); });
    const std::optional<Pull> rested =
        std::ranges::fold_left(rest_of(reader.list(), component), snapped, [&](const std::optional<Pull>& best, double rest) { return nearer(best, rest, std::nullopt); });
    return std::ranges::fold_left(rulers_of(rows, reader.part(), component) | std::views::filter([&](const Located_ruler& ruler) {
        const ON_Xform placed = gauge * reader.at(rows.owners[ruler.primitive]).placement().sized;
        return magic_enum::enum_flags_test(ruler.row.get().flags, rasm_rhino_ruler_flags_snaps) && std::ranges::any_of(reader.cache(ruler.primitive).marks.lines, [&](const ON_Line& line) {
            return ON_Line{ON_2dPoint{placed * line.from}, ON_2dPoint{placed * line.to}}.MinimumDistanceTo(at) <= pickbox_radius;
        });
    }),
        rested,
        [&](const std::optional<Pull>& best, const Located_ruler& ruler) {
            return std::ranges::fold_left(reader.cache(ruler.primitive).marks.values, best, [&](const std::optional<Pull>& nearest, double value) { return nearer(nearest, value, ruler); });
        })
        .transform([&](const Pull& pull) {
            const std::optional<ON_wString> label =
                pull.ruler.and_then([&](const Located_ruler& ruler) { return ruler_label(reader.at(rows.owners[ruler.primitive]), ruler.row, pull.value, document); });
            return Magnet{.value = pull.value, .name = label ? *label : scene::format(reader.rows(), rows.formats[rows.components[component].format], pull.value, document)};
        });
}

// --- [RESOLUTION]

auto join(const scene::List& list, scene::Evaluation& evaluation, const Hold& held, Resolution& resolution) -> void {
    std::ranges::for_each(held.drag, [&](const Drag& drag) {
        const scene::Rows& rows = *list.rows;
        const scene::Reader reader{list, evaluation, drag.part};
        auto members = scene::drag_slice(rows, drag.part, rows.joins, &rasm_rhino_drag::joins) | std::views::filter([&](const rasm_rhino_join& join) {
            return !scene::is_locked(rows, join.component) && !std::ranges::contains(drag.order, join.component) && !std::ranges::contains(drag.carried, join.component)
                   && scene::equal(evaluate(reader, join.when), 1.0);
        }) | std::views::transform(&rasm_rhino_join::component);
        const ON_Interval own = limit_of(list, evaluation, held, resolution.primary);
        const double origin = resolution.initials[resolution.primary];
        const std::optional<ON_Interval> window =
            std::ranges::fold_left(members, std::optional{ON_Interval{own.Min() - origin, own.Max() - origin}}, [&](std::optional<ON_Interval> shared, std::uint32_t component) {
                const auto range = std::bit_cast<ON_Interval>(rows.components[component].range);
                const double initial = resolution.initials[component];
                return shared.and_then([&](ON_Interval open) { return open.Intersection(ON_Interval{range.Min() - initial, range.Max() - initial}) ? std::optional{open} : std::nullopt; });
            });
        const double asked = resolution.resolved[resolution.primary] - origin;
        const double delta = window ? std::clamp(asked, window->Min(), window->Max()) : 0.0;
        const bool clamped = !members.empty() && (!window || !window->Includes(asked));
        resolution.clamped = resolution.clamped || clamped;
        resolution.resolved[resolution.primary] = clamped ? origin + delta : resolution.resolved[resolution.primary];
        std::ranges::for_each(members, [&](std::uint32_t component) { resolution.resolved[component] = resolution.initials[component] + delta; });
    });
}

auto apply_resolution(scene::List& list, Hold& held, const Resolution& resolution, scene::Clock::time_point now) -> void {
    const scene::Rows& rows = *list.rows;
    std::ranges::for_each(held.increments.keys() | std::views::filter([&rows](std::uint32_t written) { return !scene::is_locked(rows, written); }), [&](std::uint32_t component) {
        const bool asked = component == resolution.primary || (held.drag && std::ranges::contains(held.drag->order, component));
        scene::track(list, component, resolution.resolved[component], asked ? resolution.requested[component] : resolution.resolved[component]);
    });
    const auto step = [&rows](std::uint32_t component, double value) {
        const rasm_rhino_component& row = rows.components[component];
        return std::round(steps_of(row, row.increment, value).value_or(value));
    };
    const bool aligns = held.drag && resolution.capture && (!held.drag->capture || held.drag->capture->name != resolution.capture->name);
    const bool limited = (resolution.clamped && !(held.drag && held.drag->clamped)) || std::ranges::any_of(held.increments.keys(), [&](std::uint32_t component) {
        const rasm_rhino_format& format = rows.formats[rows.components[component].format];
        return (format.kind == rasm_rhino_format_kind_item || (format.kind == rasm_rhino_format_kind_number && format.digits == 0))
               && std::islessgreater(step(component, resolution.currents[component]), step(component, resolution.resolved[component]));
    });
    const id<NSHapticFeedbackPerformer> performer = NSHapticFeedbackManager.defaultPerformer;
    const std::array feedback{aligns ? std::optional{NSHapticFeedbackPatternAlignment} : std::nullopt, limited ? std::optional{NSHapticFeedbackPatternLevelChange} : std::nullopt};
    std::ranges::for_each(
        feedback | std::views::join, [performer](NSHapticFeedbackPattern pattern) { [performer performFeedbackPattern:pattern performanceTime:NSHapticFeedbackPerformanceTimeDefault]; });
    std::ranges::for_each(held.drag, [&](Drag& drag) {
        drag.capture = resolution.capture;
        drag.clamped = resolution.clamped;
    });
    held.lowering.mark(now);
}

auto follow_motion(
    scene::List& list, scene::Evaluation& evaluation, Hold& held, const Pointer& pointer, std::optional<const CRhinoViewport&> viewport, std::optional<ON_Xform> from_start = std::nullopt) -> void {
    Drag& drag = *held.drag;
    const scene::Rows& rows = *list.rows;
    const scene::Reader reader{list, evaluation, drag.part};
    const scene::Reader base{drag.base.snapshot, drag.base.evaluation, drag.part};
    const rasm_rhino_part& row = reader.row();
    const std::optional<const CRhinoDoc&> document = borrowed<const CRhinoDoc>(CRhinoDoc::FromRuntimeSerialNumber(held.document));
    const ON_3dPoint& point = pointer.point;
    const auto rolling = [&viewport, &evaluation](const ON_3dPoint& place) {
        const ON_3dPoint pixel = evaluation.screen * place;
        return viewport->MouseTrackballVector(static_cast<int>(std::lround(pixel.x * evaluation.dpi)), static_cast<int>(std::lround(pixel.y * evaluation.dpi)));
    };
    const std::optional<std::array<ON_3dVector, 2>> trackball =
        row.frame_kind == rasm_rhino_frame_kind_screen || !viewport ? std::nullopt : std::optional{std::array{rolling(drag.sampled), rolling(point)}};
    const bool geared = !from_start && (row.frame_kind == rasm_rhino_frame_kind_screen || row.frame_kind == rasm_rhino_frame_kind_facing);
    drag.geared = geared ? drag.geared + ((point - drag.sampled) * gear_of(pointer.modifiers)) : point;
    drag.sampled = point;
    const std::size_t count = drag.initials.size();
    const std::span workspace{drag.workspace};
    const auto currents = workspace.first(count);
    const auto requested = workspace.subspan(count, count);
    const auto resolved = workspace.last(count);
    currents_of(list, held, currents);
    std::ranges::copy(currents, requested.begin());
    std::ranges::copy(currents, resolved.begin());
    Resolution resolution{
        .initials = drag.initials,
        .currents = currents,
        .requested = requested,
        .resolved = resolved,
        .capture = pointer.snap.transform([](const Snap_mark& mark) { return Capture{.at = mark.point, .name = ON_wString{RhinoApp().OsnapName(mark.mode)}}; }),
        .primary = drag.primary,
    };
    const auto solving = [&] {
        invert(base,
            Sample{
                .pointer = drag.geared,
                .start = drag.start,
                .base = drag.settings.base,
                .ray = pointer.ray,
                .trackball = trackball,
                .transform = from_start,
                .constrained = pointer.snap.has_value() || drag.settings.constraint.directs(),
            },
            drag.rails,
            drag.initials,
            currents,
            requested,
            held.increments,
            pointer.snap.has_value() || from_start.has_value());
    };
    pointer.typed ? static_cast<void>(requested[resolution.primary] = *pointer.typed) : solving();
    const ON_3dPoint anchor = drag.placed.Inverse() * drag.start;
    const std::array typed{resolution.primary};
    const std::span active = pointer.typed ? std::span<const std::uint32_t>{typed} : std::span<const std::uint32_t>{drag.order};
    const auto in_frame = [&](std::uint32_t component) { return std::ranges::any_of(drag.frames, [component](rasm_rhino_range frame) { return scene::contains(frame, component); }); };
    std::ranges::for_each(active | std::views::filter(std::not_fn(in_frame)), [&](std::uint32_t component) {
        const ON_Interval limit = limit_of(list, evaluation, held, component);
        const double asked = requested[component];
        const double inside = std::clamp(asked, limit.Min(), limit.Max());
        resolution.clamped = resolution.clamped || !limit.Includes(asked);
        resolved[component] = inside;
        const bool exact = pointer.typed || pointer.snap || from_start;
        const auto pulled = exact ? std::nullopt : attract(reader, base, component, resolved, limit, point, anchor, document);
        resolved[component] = exact    ? inside
                              : pulled ? pulled->value
                                       : std::clamp(round_to(rows.components[component], held.increments.find(component)->second, inside, 0.0), limit.Min(), limit.Max());
        resolution.capture = pulled ? std::optional{Capture{.at = placement_of(base, resolved) * anchor, .name = pulled->name}} : resolution.capture;
    });
    std::ranges::for_each(drag.frames | std::views::filter([&](rasm_rhino_range frame) {
        return !pointer.typed && std::ranges::any_of(active, [frame](std::uint32_t component) { return scene::contains(frame, component); });
    }),
        [&](rasm_rhino_range frame) {
            const bool allowed = std::ranges::all_of(scene::indices_of(frame), [&](std::uint32_t component) { return limit_of(list, evaluation, held, component).Includes(requested[component]); });
            resolution.clamped = resolution.clamped || !allowed;
            const std::span<const double> accepted = allowed ? requested : currents;
            std::ranges::copy(scene::slice(accepted, frame), scene::slice(resolved, frame).begin());
        });
    const rasm_rhino_range pressure = scene::drag_of(rows, drag.part)->pressure;
    const std::optional<double> pressed = pressure.count == 0U || scene::is_locked(rows, pressure.first)
                                              ? std::nullopt
                                              : pointer.pressure.and_then([&](double force) { return scene::scale_of(rows.components[pressure.first]).value_at(std::clamp(force, 0.0, 1.0)); });
    std::ranges::for_each(pressed, [&](double force) {
        resolved[pressure.first] = force;
        requested[pressure.first] = force;
    });
    join(list, evaluation, held, resolution);
    apply_resolution(list, held, resolution, pointer.at);
}

auto pointer_evaluation(scene::List& list, const Hold& held, const CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<std::reference_wrapper<scene::Evaluation>, Refusal> {
    return require(scene::drag_of(*list.rows, held.part()).has_value(), Refusal::declined).and_then([&] { return evaluation_at(list, viewport, pointer.at); });
}

auto require_hold(const scene::Rows& rows, const Hold& held, std::uint32_t component) -> std::expected<void, Refusal> {
    return require(held.increments.contains(component) && !scene::is_locked(rows, component), Refusal::declined);
}

auto assign(scene::List& list, scene::Evaluation& evaluation, Hold& held, std::uint32_t component, double value, scene::Clock::time_point now) -> void {
    const ON_Interval limit = limit_of(list, evaluation, held, component);
    const std::size_t count = list.values.size();
    std::vector<double> local(held.drag ? 0U : 3U * count);
    const std::span workspace = held.drag ? std::span{held.drag->workspace} : std::span{local};
    const auto currents = workspace.first(count);
    const auto requested = workspace.subspan(count, count);
    const auto resolved = workspace.last(count);
    std::ranges::transform(list.values, currents.begin(), &scene::Value::current);
    std::ranges::copy(currents, requested.begin());
    std::ranges::copy(currents, resolved.begin());
    Resolution resolution{
        .initials = held.drag ? std::span<const double>{held.drag->initials} : std::span<const double>{},
        .currents = currents,
        .requested = requested,
        .resolved = resolved,
        .primary = component,
        .clamped = !limit.Includes(value),
    };
    resolution.requested[component] = value;
    resolution.resolved[component] = std::clamp(value, limit.Min(), limit.Max());
    join(list, evaluation, held, resolution);
    apply_resolution(list, held, resolution, now);
}

auto press_at(const std::shared_ptr<scene::List>& list, std::uint32_t part, const Pointer& pointer, std::uint32_t document, std::invocable auto evaluate_at) -> std::expected<Hold, Refusal> {
    scene::List& target = *list;
    const scene::Rows& rows = *target.rows;
    const auto components = [&] {
        const rasm_rhino_part& row = rows.parts[part];
        const bool enabled = !magic_enum::enum_flags_test(row.flags, rasm_rhino_part_flags_disabled) && !magic_enum::enum_flags_test(rows.presence, rasm_rhino_presence_flags_disabled);
        return require(enabled, Refusal::declined).and_then([&] {
            std::vector<std::uint32_t> writes;
            std::ranges::set_union(rows.facts[part].writes, scene::indices_of(row.step), std::back_inserter(writes));
            const bool writable = std::ranges::any_of(writes, [&rows](std::uint32_t component) { return !scene::is_locked(rows, component); });
            return require(writable, Refusal::declined).transform([&] { return std::move(writes); });
        });
    };
    const auto acquire = [&](const std::vector<std::uint32_t>& writes, scene::Evaluation& evaluation) {
        const scene::Reader reader{target, evaluation, part};
        std::vector<double> initials = scene::values_of(target, &scene::Value::current);
        const ON_Xform motions = outer_of(reader, initials);
        const auto requested = scene::drag_slice(rows, part, rows.motions, &rasm_rhino_drag::motions);
        std::vector<Rail_path> rails = requested | std::views::transform([&](const rasm_rhino_motion& motion) {
            const auto path = [&] {
                const rasm_rhino_rail& rail = rows.rails[motion.rail];
                auto curve = rail_of(reader, rail);
                double length{};
                const bool along = magic_enum::enum_flags_test(rail.flags, rasm_rhino_rail_flags_by_length) && curve && curve->GetLength(&length) && std::isnormal(length);
                return Rail_path{.curve = std::move(curve), .length = along ? std::optional{length} : std::nullopt};
            };
            return motion.kind == rasm_rhino_motion_kind_along ? path() : Rail_path{};
        }) | std::ranges::to<std::vector>();
        return settings_of(reader, rails, motions * framing_of(reader), motions, pointer.point, document).transform([&](Settings settings) {
            std::flat_map<std::uint32_t, double> increments = writes
                                                              | std::views::transform([&](std::uint32_t component) { return std::pair{component, increment_of(reader, component)}; })
                                                              | std::ranges::to<std::flat_map<std::uint32_t, double>>();
            scene::Drag_base base = scene::base_of(target, evaluation);
            const ON_Xform placed = placement_of(reader, initials);
            std::vector<rasm_rhino_range> frames = requested | std::views::filter(scene::moves_plane) | std::views::transform(&rasm_rhino_motion::components) | std::ranges::to<std::vector>();
            std::vector<double> workspace(3U * initials.size());
            std::vector<std::uint32_t> order =
                requested | std::views::transform([](const rasm_rhino_motion& motion) { return scene::indices_of(motion.components); }) | std::views::join | std::ranges::to<std::vector>();
            const rasm_rhino_range step = reader.row().step;
            const std::uint32_t primary = step.count != 0U ? step.first : (order.empty() ? writes.front() : order.front());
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
                        .initials = std::move(initials),
                        .workspace = std::move(workspace),
                        .rails = std::move(rails),
                        .frames = std::move(frames),
                        .placed = placed,
                        .order = std::move(order),
                        .start = pointer.point,
                        .sampled = pointer.point,
                        .geared = pointer.point,
                        .part = part,
                        .primary = primary,
                    },
                .document = document,
            };
        });
    };
    return require(part < rows.parts.size(), Refusal::out_of_range).and_then(components).and_then([&](const auto& writes) {
        return std::invoke(evaluate_at).and_then([&](scene::Evaluation& evaluation) { return acquire(writes, evaluation); });
    });
}

}

// --- [VALUES]

auto press(const std::shared_ptr<scene::List>& list, std::uint32_t part, const CRhinoViewport& viewport, const Pointer& pointer, std::uint32_t document) -> std::expected<Hold, Refusal> {
    return press_at(list, part, pointer, document, [&] { return evaluation_at(*list, viewport, pointer.at); });
}

auto press(const std::shared_ptr<scene::List>& list, std::uint32_t part, const ON_3dPoint& origin, std::uint32_t document, scene::Clock::time_point now) -> std::expected<Hold, Refusal> {
    return press_at(list, part, Pointer{.point = origin, .ray = {}, .screen = {}, .pressure = {}, .at = now, .modifiers = 0U}, document, [&] {
        return std::expected<std::reference_wrapper<scene::Evaluation>, Refusal>{std::ref(scene::viewless(*list, now))};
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
    const auto measured = pointer_evaluation(list, held, viewport, pointer);
    std::ranges::for_each(borrowed(measured ? &measured->get() : nullptr), [&](scene::Evaluation& evaluation) { follow_motion(list, evaluation, held, pointer, viewport); });
}

auto apply_move(scene::List& list, Hold& held, const CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<ON_Xform, Refusal> {
    return pointer_evaluation(list, held, viewport, pointer).transform([&](scene::Evaluation& evaluation) {
        follow_motion(list, evaluation, held, pointer, viewport);
        const scene::Reader base{held.drag->base.snapshot, held.drag->base.evaluation, held.drag->part};
        const auto currents = std::span{held.drag->workspace}.first(held.drag->initials.size());
        currents_of(list, held, currents);
        return ON_Xform{placement_of(base, currents) * held.drag->placed.Inverse()};
    });
}

auto apply_move(scene::List& list, Hold& held, const ON_Xform& from_start, scene::Clock::time_point now) -> std::expected<void, Refusal> {
    return require(held.drag && from_start.IsValid(), Refusal::declined).and_then([&] {
        const ON_3dPoint point = from_start * held.drag->start;
        return require(point.IsValid(), Refusal::invalid).transform([&] {
            follow_motion(list, scene::viewless(list, now), held, Pointer{.point = point, .ray = {}, .screen = {}, .pressure = {}, .at = now, .modifiers = 0U}, std::nullopt, from_start);
        });
    });
}

auto move(scene::List& list, Hold& held, std::uint32_t component, double value, scene::Clock::time_point now) -> void {
    const auto measured = require_hold(*list.rows, held, component).and_then([&] { return valid(value); });
    std::ranges::for_each(measured ? std::optional{*measured} : std::nullopt, [&](double accepted) { assign(list, scene::viewless(list, now), held, component, accepted, now); });
}

auto apply_move(scene::List& list, Hold& held, std::uint32_t component, double value, scene::Clock::time_point now) -> std::expected<void, Refusal> {
    return require_hold(*list.rows, held, component).and_then([&] { return valid(value); }).transform([&](double accepted) {
        assign(list, scene::viewless(list, now), held, component, accepted, now);
    });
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
