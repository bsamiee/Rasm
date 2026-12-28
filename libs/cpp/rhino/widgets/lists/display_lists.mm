#include "display_lists.hpp"

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_set>
#include <functional>
#include <iterator>
#include <list>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/requirements.hpp"
#include "data/outcomes/traversal.hpp"
#include "display_lists.h"
#include "evaluations.hpp"
#include "motions.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/callbacks.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/viewport/displays.hpp"
#include "rhino/widgets/drawing/styles.hpp"
#include "rhino/widgets/hosts/scenes.hpp"
#include "rhino/widgets/interaction/events.hpp"
#include "rhino/widgets/text/lettering.hpp"
#include "rows.hpp"
#include "scalars.hpp"

using data::outcomes::all;
using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::require;
using data::outcomes::traverse;

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto mark(List& list, std::uint32_t part, Mark_state marked) noexcept -> void { list.revision += std::exchange(list.marked[part], marked) == marked ? 0U : 1U; }

auto is_disabled(const List_snapshot& list, std::uint32_t part) -> bool {
    const Rows& rows = *list.rows;
    const auto held = [&list, &rows](
                          std::uint32_t index) { return magic_enum::enum_flags_test(rows.parts[index].flags, rhino_part_flags_disabled) || rows.facts[index].locked || list.marked[index].locked; };
    return magic_enum::enum_flags_test(rows.presence, rhino_presence_flags_disabled) || held(part) || held(rows.parts[part].group);
}

auto state_of(const List_snapshot& list, std::uint32_t part, const Interaction& interaction, std::span<const double> values) -> rhino_style_state {
    const Rows& rows = *list.rows;
    const std::uint32_t group = rows.parts[part].group;
    const auto selected = [&list, &rows, values](std::uint32_t index) {
        const rhino_input& input = rows.parts[index].input;
        return list.marked[index].selected || (input.kind == rhino_input_kind_choose && equal(values.empty() ? list.values[input.component].current : values[input.component], input.choice));
    };
    const bool faulted = interaction.pressed && interaction.pressed->faulted;
    return is_disabled(list, part)                      ? rhino_style_state_disabled
           : in_group(rows, group, interaction.held())  ? (faulted ? rhino_style_state_faulted : rhino_style_state_pressed)
           : selected(part) || selected(group)          ? rhino_style_state_selected
           : in_group(rows, group, interaction.hovered) ? rhino_style_state_hover
                                                        : rhino_style_state_idle;
}

auto change_state(List& list, std::uint32_t part, rhino_style_state from, rhino_style_state to, Clock::time_point now) -> void {
    auto& change = list.changes[part];
    const auto until = from != to && change.to != to ? std::optional{Clock::after(now, list.rows->longest_transition)} : std::nullopt;
    std::ranges::for_each(until, [&](Clock::time_point end) {
        change = {.at = now, .from = from, .to = to, .hover_viewport = from == rhino_style_state_hover ? list.interaction.hover_viewport : 0U};
        list.settled = std::max(list.settled, end);
    });
}

auto enter(List& list, const Interaction& next, Clock::time_point now) -> void {
    const Rows& rows = *list.rows;
    const auto group = [&rows](std::uint32_t part) { return rows.parts[part].group; };
    const auto& current = list.interaction;
    std::array groups{current.held().transform(group), current.hovered.transform(group), next.held().transform(group), next.hovered.transform(group)};
    std::ranges::sort(groups);
    const auto touched = std::ranges::subrange{groups.begin(), std::ranges::unique(groups).begin()} | std::views::join;
    const auto members = [&rows](std::uint32_t index) -> std::span<const std::uint32_t> { return rows.facts[index].members; };
    std::ranges::for_each(
        touched | std::views::transform(members) | std::views::join, [&](std::uint32_t part) { change_state(list, part, state_of(list, part, list.interaction), state_of(list, part, next), now); });
    list.revision += std::exchange(list.interaction, next) == next ? 0U : 1U;
    settle(list, now);
}

namespace {

auto rest(List& list, double Value::* at, std::ranges::input_range auto&& components) noexcept -> void {
    const auto target = [&](std::uint32_t component) -> Value& { return list.values[component]; };
    const auto internal = [](const Value& value) static { return !value.external; };
    std::ranges::for_each(std::forward<decltype(components)>(components) | std::views::transform(target) | std::views::filter(internal), [at](Value& value) { value = value.rested(value.*at); });
    list.revision += 1U;
}

auto rest(List& list, double Value::* at) noexcept -> void {
    const auto edit = list.editing.lock();
    edit ? rest(list, at, edit->components) : rest(list, at, indices_of(list.values));
}

auto changed(List& list, Clock::time_point until) -> void {
    list.revision += 1U;
    list.settled = std::max(list.settled, until);
    values::contain([&] { redraw(list); });
}

auto external_values(List& list, std::span<const rhino_value_sample> rows, bool initial) -> std::expected<bool, values::Rhino_error> {
    const auto edit = list.editing.lock();
    std::flat_set<std::uint32_t> distinct;
    return traverse(rows, [&](const rhino_value_sample& row) {
        return data::outcomes::present(list.rows->component_index(row.component), values::Rhino_error::missing).and_then([&](std::uint32_t component) {
            return all(require(std::isfinite(row.value) && distinct.insert(component).second, values::Rhino_error::invalid),
                require((!edit || !edit->components.contains(component)) && (initial || list.values[component].external), values::Rhino_error::declined))
                .transform([&] { return std::pair{component, row.value}; });
        });
    }).transform([&](const std::vector<std::pair<std::uint32_t, double>>& updates) {
        std::ranges::for_each(updates, [&](const auto& row) {
            const auto& [component, value] = row;
            auto& state = list.values[component];
            state = state.accepted(state.current);
            state.initial = initial ? value : state.initial;
            state.requested = value;
            state.external = true;
        });
        return !updates.empty();
    });
}

}

auto set_samples(List& list, const rhino_value_samples& samples, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return build_from(
        [&](rhino_value_sample_kind kind, std::span<const rhino_value_sample> rows) -> std::expected<bool, values::Rhino_error> {
            switch (kind) {
            case rhino_value_sample_kind_initial:
            case rhino_value_sample_kind_requested:
                return external_values(list, rows, kind == rhino_value_sample_kind_initial);
            case rhino_value_sample_kind_released:
                return require(rows.empty(), values::Rhino_error::invalid).transform([&] {
                    auto external = list.values | std::views::filter(&Value::external);
                    const bool releasing = !external.empty();
                    std::ranges::for_each(external, [](Value& value) static { value = value.rested(value.current); });
                    return releasing;
                });
            }
            __builtin_verbose_trap("drawing", "unrecognized value sample");
        },
        values::enumerator_of(samples.kind),
        values::elements_of(samples.rows, samples.count))
        .transform([&](bool updated) {
            const auto until = updated ? std::optional{Clock::after(now, list.rows->longest_transition)} : std::nullopt;
            std::ranges::for_each(until, [&list](Clock::time_point end) { changed(list, end); });
        });
}

auto ease(List& list, std::uint32_t first, std::span<const double> values, const rhino_transition& transition, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return require(std::in_range<std::uint32_t>(values.size()) && holds(list.values.size(), {.first = first, .count = static_cast<std::uint32_t>(values.size())}), values::Rhino_error::out_of_range)
        .and_then([&] { return require(std::ranges::all_of(values, [](double value) static { return std::isfinite(value); }), values::Rhino_error::invalid); })
        .transform([&] {
            const auto edit = list.editing.lock();
            const auto moves = [&](std::uint32_t component, double target) {
                const Value& value = list.values[component];
                const bool retargeted = !identical(value.requested, target) || !identical(value.initial, target);
                const bool snapped = transition.seconds == 0.0 && !identical(value.current, target);
                const bool updated = value.external ? !identical(value.current, target) : (!edit || !edit->components.contains(component)) && (retargeted || snapped);
                return updated ? std::optional{component} : std::nullopt;
            };
            auto changes = std::views::zip_transform(moves, std::views::iota(first), values) | std::views::join;
            const std::ranges::subrange moved{changes};
            const auto span = moved.empty() ? std::nullopt : std::optional{span_of(transition)};
            std::ranges::for_each(span, [&](double duration) {
                std::ranges::for_each(moved, [&](std::uint32_t component) {
                    Value& value = list.values[component];
                    const double target = values[component - first];
                    const double from = value.at(now);
                    const double travel = ON_IsValid(from) && ON_IsValid(target) ? duration : 0.0;
                    value = value.external
                                ? value.accepted(target)
                                : Value{.current = travel > 0.0 ? from : target, .initial = target, .requested = target, .from = from, .changed = now, .transition = transition, .duration = travel};
                });
                changed(list, Clock::after(now, std::max(list.rows->longest_transition, duration)));
            });
        });
}

auto track(List& list, std::uint32_t component, double current, double requested) noexcept -> void {
    Value& value = list.values[component];
    value = value.external ? value.accepted(current)
                           : Value{.current = current, .initial = value.initial, .requested = requested, .from = current, .changed = value.changed, .transition = value.transition};
    list.revision += 1U;
}

auto freeze(List& list) noexcept -> void { rest(list, &Value::current); }

auto freeze(List& list, std::span<const std::uint32_t> components) noexcept -> void { rest(list, &Value::current, components); }

auto base_of(const List& list, const Evaluation& evaluation) -> Drag_base {
    return Drag_base{
        .snapshot =
            List_snapshot{
                .rows = list.rows,
                .values = list.values | std::views::transform([](const Value& value) static { return Value{}.rested(value.current); }) | std::ranges::to<std::vector>(),
                .revision = list.revision,
                .defined = list.defined,
                .interaction = list.interaction
            },
        .evaluation = Evaluation{
            .revision = evaluation.revision,
            .dpi = evaluation.dpi,
            .memos = std::vector<Memo>(evaluation.memos.size()),
            .stack = std::vector<double>(evaluation.stack.size()),
            .placements = evaluation.placements,
            .tracks = decltype(Evaluation::tracks)(evaluation.tracks.size()),
            .taken = evaluation.taken,
            .screen = evaluation.screen,
            .unproject = evaluation.unproject,
            .view = evaluation.view,
            .viewport = evaluation.viewport,
            .dark = evaluation.dark
        }
    };
}

auto restore(List& list) noexcept -> void { rest(list, &Value::initial); }

auto restore(List& list, std::span<const std::uint32_t> components) noexcept -> void { rest(list, &Value::initial, components); }

auto parts_of(const List_snapshot& list, const Selection& selection) noexcept -> rhino_range {
    return selection.parts.value_or(rhino_range{.first = 0U, .count = static_cast<std::uint32_t>(list.rows->parts.size())});
}

auto is_selected(const Reader& reader, const Selection& selection) -> bool {
    const rhino_part& part = reader.row();
    const Part_facts& facts = reader.rows().facts[reader.part()];
    const Placement& placement = reader.placement();
    const bool taken = !selection.inputs || ((*selection.inputs >> std::to_underlying(part.input.kind)) & 1U) != 0U;
    const bool answered = !selection.responsive || facts.responsive;
    const bool culled = std::ranges::binary_search(selection.culled, reader.part());
    const rhino_style& row = style_of(reader, part.style);
    const bool explicit_depth = (row.flags & (rhino_style_flags_visible | rhino_style_flags_xray | rhino_style_flags_overlay)) != 0U;
    const bool foreground = !facts.field && (explicit_depth ? magic_enum::enum_flags_test(row.flags, rhino_style_flags_overlay) : row.occluded_opacity > 0.0);
    return !magic_enum::enum_flags_test(reader.rows().presence, rhino_presence_flags_hidden) && taken && answered && !culled && placement.visible && !reader.list().marked[reader.part()].hidden
           && placement.opacity > 0.0 && (selection.depth == Depth::every || (selection.depth == Depth::front) == foreground);
}

// --- [COMPARISON]

namespace {

auto alike(const rhino_motion& left, const rhino_motion& right) -> bool { return left.kind == right.kind && left.axes == right.axes && identical(left.components, right.components); }

auto same_scalar(const Rows& prior, const rhino_scalar& from, const Rows& next, const rhino_scalar& to) -> bool {
    return identical(from.constant, to.constant) && same_program(prior, from.program, next, to.program);
}

auto same_scalars(const Rows& prior, rhino_range from, const Rows& next, rhino_range to) -> bool {
    return std::ranges::equal(slice(prior.scalars, from), slice(next.scalars, to), [&](const rhino_scalar& left, const rhino_scalar& right) { return same_scalar(prior, left, next, right); });
}

auto same_place(const Rows& prior, const rhino_place& from, const Rows& next, const rhino_place& to) -> bool {
    return same_scalar(prior, from.x, next, to.x) && same_scalar(prior, from.y, next, to.y) && same_scalar(prior, from.z, next, to.z);
}

auto same_group(const Rows& prior, std::uint32_t from, const Rows& next, std::uint32_t to) -> bool {
    const auto first = prior.parts[from].group;
    const auto second = next.parts[to].group;
    return (first == from && second == to) || next.part_index(prior.parts[first].id) == second;
}

auto same(const Rows& prior, const rhino_rail& from, const Rows& next, const rhino_rail& to) -> bool {
    return from.path.degree == to.path.degree && from.path.flags == to.path.flags && from.by_length == to.by_length && identical(from.curve, to.curve) && same_scalar(prior, from.from, next, to.from)
           && same_scalar(prior, from.to, next, to.to) && same_scalars(prior, from.path.places, next, to.path.places)
           && std::ranges::equal(slice(prior.rail_maps, from.mappings),
               slice(next.rail_maps, to.mappings),
               [&](const rhino_rail_map& before, const rhino_rail_map& after) {
                   return identical(before.curve, after.curve) && identical(before.domain, after.domain) && same_scalar(prior, before.from, next, after.from)
                          && same_scalar(prior, before.to, next, after.to);
               })
           && (from.path.places.count != 0U || prior.geometries[from.geometry] == next.geometries[to.geometry]);
}

auto same(const Rows& prior, const rhino_motion& from, const Rows& next, const rhino_motion& to) -> bool {
    return alike(from, to) && from.flags == to.flags && identical(from.plane, to.plane) && same_place(prior, from.origin, next, to.origin) && same_scalars(prior, from.spans, next, to.spans)
           && (!rides(from) || same(prior, prior.rails[from.rail], next, next.rails[to.rail]));
}

auto same_component(const rhino_component& before, const rhino_component& after) -> bool {
    return before.flags == after.flags && before.rest.count == after.rest.count && identical(before.curve, after.curve) && identical(before.range, after.range) && identical(before.soft, after.soft)
           && identical(before.increment, after.increment) && identical(before.origin, after.origin) && identical(before.whole, after.whole);
}

auto same_constraint(const Rows& prior, const rhino_constraint& from, const Rows& next, const rhino_constraint& to) -> bool {
    const auto same_shape = [&] {
        switch (from.kind) {
        case rhino_constraint_kind_none:
        case rhino_constraint_kind_construction_plane:
        case rhino_constraint_kind_target_plane:
            return true;
        case rhino_constraint_kind_line:
            return identical(from.data.line, to.data.line);
        case rhino_constraint_kind_arc:
            return identical(from.data.arc, to.data.arc);
        case rhino_constraint_kind_circle:
            return identical(from.data.circle, to.data.circle);
        case rhino_constraint_kind_plane:
        case rhino_constraint_kind_virtual_plane:
            return identical(from.data.plane, to.data.plane);
        case rhino_constraint_kind_sphere:
            return identical(from.data.sphere, to.data.sphere);
        case rhino_constraint_kind_cylinder:
            return identical(from.data.cylinder, to.data.cylinder);
        case rhino_constraint_kind_geometry:
            return prior.geometries[from.data.geometry] == next.geometries[to.data.geometry] && identical(from.offset, to.offset) && from.wire_density == to.wire_density && from.face == to.face;
        }
        __builtin_verbose_trap("drawing", "constraint outside rhino_constraint_kind");
    };
    return from.kind == to.kind && same_shape();
}

auto same_guide(const Rows& prior, const rhino_guide& from, const Rows& next, const rhino_guide& to) -> bool {
    const auto same_object = [](const rhino_object& object, const rhino_object& other) static { return object.document == other.document && identical(object.id, other.id); };
    return from.flags == to.flags && from.elevator == to.elevator && identical(from.draw_bounds, to.draw_bounds) && same_object(from.base_object.object, to.base_object.object)
           && identical(from.base_object.component, to.base_object.component) && same_object(from.excluded, to.excluded) && same_constraint(prior, from.constraint, next, to.constraint);
}

auto same_input(const Rows& prior, std::uint32_t from, const Rows& next, std::uint32_t to) -> bool {
    const auto& first = prior.parts[from];
    const auto& second = next.parts[to];
    const auto scalar = [&](const rhino_scalar& left, const rhino_scalar& right) { return same_scalar(prior, left, next, right); };
    const auto scalars = [&](rhino_range left, rhino_range right) { return same_scalars(prior, left, next, right); };
    const auto motions = [&](rhino_range left, rhino_range right) {
        return std::ranges::equal(slice(prior.motions, left), slice(next.motions, right), [&](const rhino_motion& before, const rhino_motion& after) { return same(prior, before, next, after); });
    };
    const auto joins = [&](rhino_range left, rhino_range right) {
        return std::ranges::equal(slice(prior.joins, left), slice(next.joins, right), [&](const rhino_join& before, const rhino_join& after) {
            return before.component == after.component && scalar(before.when, after.when);
        });
    };
    const auto dragged = [&](const rhino_drag& left, const rhino_drag& right) {
        const auto snap = [&](const rhino_snap_curve& before, const rhino_snap_curve& after) {
            return before.extent == after.extent && before.flags == after.flags && before.inference == after.inference && same(prior, prior.rails[before.rail], next, next.rails[after.rail]);
        };
        return left.flags == right.flags && range_key(left.pressure) == range_key(right.pressure) && same_guide(prior, left.guide, next, right.guide) && scalars(left.base, right.base)
               && scalars(left.distance, right.distance) && scalars(left.snap_points, right.snap_points) && scalars(left.construction_points, right.construction_points)
               && motions(left.motions, right.motions) && joins(left.joins, right.joins)
               && std::ranges::equal(slice(prior.snap_curves, left.snap_curves), slice(next.snap_curves, right.snap_curves), snap)
               && std::ranges::equal(slice(prior.objects, left.previews), slice(next.objects, right.previews));
    };
    const auto& left = first.input;
    const auto& right = second.input;
    const auto compatible = [&] {
        switch (left.kind) {
        case rhino_input_kind_passive:
        case rhino_input_kind_press:
            return true;
        case rhino_input_kind_choose:
            return left.component == right.component && identical(left.choice, right.choice);
        case rhino_input_kind_hold:
            return dragged(prior.drags[left.drag], next.drags[right.drag]) && motions(first.motions, second.motions) && first.frame_kind == second.frame_kind && identical(first.xaxis, second.xaxis)
                   && identical(first.yaxis, second.yaxis) && same_place(prior, first.origin, next, second.origin) && same_place(prior, first.repeat_offset, next, second.repeat_offset)
                   && scalar(first.repeat, second.repeat) && scalar(first.repeat_rotation, second.repeat_rotation);
        case rhino_input_kind_enclose:
            return joins(left.joins, right.joins) && scalars(left.places, right.places);
        case rhino_input_kind_carry:
            return left.onto == right.onto;
        }
        __builtin_verbose_trap("drawing", "input outside rhino_input_kind");
    };
    const bool same_flags = ((first.flags ^ second.flags) & ~std::to_underlying(rhino_part_flags_output)) == 0U;
    return left.kind == right.kind && same_flags && identical(first.viewport, second.viewport) && same_group(prior, from, next, to) && range_key(first.step) == range_key(second.step)
           && range_key(first.scroll) == range_key(second.scroll) && first.click.count == second.click.count && first.secondary.count == second.secondary.count && compatible();
}

}

auto same(const Rows& rows, const rhino_motion& left, const rhino_motion& right) -> bool { return same(rows, left, rows, right); }

auto same(const Rows& rows, const rhino_rail& from, const rhino_rail& to) -> bool { return same(rows, from, rows, to); }

// --- [REDEFINITION]

namespace {

auto keeps(const List& live, const Rows& next) -> bool {
    const Rows& shown = *live.rows;
    const auto component = [&](std::uint32_t held) {
        const rhino_component& before = shown.components[held];
        const auto compatible = [&](std::uint32_t to) {
            const rhino_component& after = next.components[to];
            const rhino_format& previous = shown.formats[before.format];
            const rhino_format& current = next.formats[after.format];
            return to == held && same_component(before, after) && previous.kind == current.kind && previous.dimension == current.dimension && previous.angle == current.angle
                   && identical(previous.factor, current.factor) && same_scalars(shown, before.rest, next, after.rest)
                   && std::ranges::equal(slice(shown.landmarks, before.landmarks), slice(next.landmarks, after.landmarks), identical<double>, &rhino_landmark::at, &rhino_landmark::at);
        };
        return next.component_index(before.id).transform(compatible).value_or(false);
    };
    const auto part = [&](std::uint32_t held) {
        const rhino_part& before = shown.parts[held];
        const auto& written = shown.facts[held].writes;
        return next.part_index(before.id)
            .transform([&](std::uint32_t to) {
                return same_input(shown, held, next, to) && written == next.facts[to].writes
                       && std::ranges::all_of(std::views::concat(std::span{written}, indices_of(before.step), indices_of(before.scroll)), component);
            })
            .value_or(false);
    };
    const auto edit = live.editing.lock();
    const auto pressed = live.interaction.held();
    const bool same_columns = live.values.size() == next.values.size();
    const bool kept = !edit
                      || (same_columns && std::ranges::all_of(edit->parts, part) && std::ranges::all_of(edit->components, component)
                          && std::ranges::equal(shown.components, next.components, {}, &rhino_component::id, &rhino_component::id));
    const bool captured = edit || pressed;
    constexpr auto admission = rhino_presence_flags_hidden | rhino_presence_flags_disabled;
    return live.read_depth() == 0U && (!captured || (shown.presence & admission) == (next.presence & admission)) && kept && (!pressed || (edit && edit->parts.contains(*pressed)) || part(*pressed));
}

auto successor_of(const List& live, const std::shared_ptr<const Rows>& rows) -> List_snapshot {
    const Rows& prior = *live.rows;
    const auto edit = live.editing.lock();
    const bool keyframed = magic_enum::enum_flags_test(rows->presence, rhino_presence_flags_keyframed);
    const auto value_of = [&](const rhino_component& component, double given) {
        return prior.component_index(component.id)
            .transform([&](std::uint32_t index) {
                const Value& shown = live.values[index];
                const bool writes = edit && edit->components.contains(index);
                Value next = writes || (!keyframed && identical(shown.requested, given) && same_component(prior.components[index], component)) ? shown : Value{}.rested(given);
                next.initial = writes ? shown.initial : given;
                return shown.external ? shown.accepted(given) : next;
            })
            .value_or(Value{}.rested(given));
    };
    auto values = std::views::zip_transform(value_of, rows->components, rows->values) | std::ranges::to<std::vector>();
    std::vector<Change> changes(rows->parts.size());
    std::vector<Mark_state> marked(rows->parts.size());
    std::ranges::for_each(indices_of(rows->parts), [&](std::uint32_t part) {
        std::ranges::for_each(prior.part_index(rows->parts[part].id), [&](std::uint32_t from) {
            marked[part] = live.marked[from];
            changes[part] = same_group(prior, from, *rows, part) ? live.changes[from] : Change{};
        });
    });
    const double longest = rows->longest_transition;
    const auto latest = [](std::ranges::input_range auto times) static { return std::ranges::fold_left(times, Clock::time_point{}, std::ranges::max); };
    const auto settled = std::max(latest(values | std::views::transform([longest](const Value& value) { return Clock::after(value.changed, std::max(longest, value.duration)); })),
        latest(changes | std::views::transform([longest](const Change& change) { return Clock::after(change.at, longest); })));
    return {
        .rows = rows,
        .values = std::move(values),
        .changes = std::move(changes),
        .marked = std::move(marked),
        .revision = live.revision + 1U,
        .defined = live.defined + 1U,
        .settled = settled,
        .interaction = live.interaction
    };
}

auto departure_of(const List& live, const Rows& next, Clock::time_point now) -> std::optional<Departure> {
    const bool drawn = std::ranges::any_of(live.evaluations, [](const Evaluation& held) static { return static_cast<bool>(held.published); });
    const auto departed = [&] -> std::optional<Departure> {
        const Rows& shown = *live.rows;
        auto anonymous = indices_of(next.parts) | std::views::filter([&](std::uint32_t part) { return next.parts[part].id == 0U; }) | std::views::transform([&](std::uint32_t part) {
            return next.facts[part].drawn;
        }) | std::ranges::to<std::flat_multiset<std::uint64_t>>();
        const auto stays = [&](std::uint32_t part) {
            const auto id = shown.parts[part].id;
            const auto digest = shown.facts[part].drawn;
            const auto match = [&] {
                const auto found = anonymous.find(digest);
                const auto prior = found != anonymous.end() ? std::optional{found} : std::nullopt;
                std::ranges::for_each(prior, [&](const auto& one) { anonymous.erase(one); });
                return prior.has_value();
            };
            return id == 0U ? match() : next.part_index(id).transform([&](std::uint32_t to) { return next.facts[to].drawn == digest; }).value_or(false);
        };
        double longest{};
        std::vector<std::uint32_t> parts;
        std::ranges::for_each(indices_of(shown.parts), [&](std::uint32_t part) {
            const auto leave = [&] { return std::ranges::max(themes_of(shown, shown.parts[part]) | std::views::transform([&](const rhino_style& style) { return spans_of(shown, style).leave; })); };
            const double seconds = stays(part) ? 0.0 : leave();
            parts.append_range(seconds > 0.0 ? std::optional{part} : std::nullopt);
            longest = std::max(longest, seconds);
        });
        return parts.empty() ? std::nullopt : std::optional{Departure{.evaluations = {}, .parts = std::move(parts), .until = Clock::after(now, longest)}};
    };
    return drawn ? departed() : std::nullopt;
}

}

auto notify_redefinition(List& list, Clock::time_point now) -> void {
    values::contain([&] {
        const auto generation = list.defined;
        const auto state = lock_scene(list.state);
        const auto current = [&] { return state && list.current(generation) && list.registration.active() && state->lists.find(list.handle); };
        const auto retire = [&](rhino_display_event_kind kind, std::optional<std::uint32_t>& part, unsigned int& serial) -> std::optional<Event> {
            const auto review = [&] -> std::optional<Event> {
                const auto view = viewport::viewport_of(serial);
                const auto last = std::ranges::find(list.evaluations, serial, &Evaluation::viewport);
                const auto eligible = [&] {
                    const auto& row = list.rows->parts[*part];
                    const auto shown = [&] {
                        const auto sample = shown_in(list, *view, now);
                        return sample && evaluate(Reader{list, *sample, *part}, row.shown) > 0.0;
                    };
                    const bool same_view = last == list.evaluations.end() || (last->view.id == view->ViewportId() && last->view.document == view->DocumentRuntimeSerialNumber());
                    return list.rows->facts[*part].responsive && (kind != rhino_display_event_kind_focused || row.input.kind != rhino_input_kind_passive) && !list.marked[*part].hidden
                           && !is_disabled(list, *part) && same_view && belongs_to(row, view->ViewportId())
                           && magic_enum::enum_flags_test(presentation(list, *view).flags, rhino_display_presentation_flags_live)
                           && (row.shown.program.count == 0U ? row.shown.constant > 0.0 : shown());
                };
                const auto release = [&] -> std::optional<Event> {
                    part.reset();
                    serial = 0U;
                    list.measurements.clear();
                    return last == list.evaluations.end() ? Event::in(kind, view) : Event{.object = {.document = last->view.document, .id = {}}, .kind = kind, .viewport = last->view.id};
                };
                return part && view && values::contain(false, eligible) ? std::nullopt : release();
            };
            return part || serial != 0U ? list.read(now, review) : std::nullopt;
        };
        auto& interaction = list.interaction;
        const auto hover = retire(rhino_display_event_kind_hovered, interaction.hovered, interaction.hover_viewport);
        const auto focus = retire(rhino_display_event_kind_focused, interaction.focused, interaction.focus_viewport);
        const auto due = [&](const std::optional<Event>& event [[clang::lifetimebound]], const std::optional<std::uint32_t>& part) {
            return event && !part && current() ? std::optional<const Event&>{*event} : std::nullopt;
        };
        const auto standing = [&] { return require(current(), values::Rhino_error::mismatched); };
        const auto notify = [&list](const Event& event) { widgets::notify(list, event); };
        return standing()
            .transform([&] {
                notify({.kind = rhino_display_event_kind_adopted, .definition = generation});
                std::ranges::for_each(due(hover, interaction.hovered), notify);
                std::ranges::for_each(due(focus, interaction.focused), notify);
            })
            .and_then(standing)
            .transform([&] { return host_handles(*state, list.handle); })
            .and_then([&](const std::vector<rhino_handle>& attached) {
                std::ranges::for_each(attached | std::views::take_while([&](rhino_handle) { return current(); }),
                    [&](rhino_handle handle) { return state->hosts.copy(handle).transform([now](const std::shared_ptr<Host>& host) { host->redefined(now); }); });
                return require(!attached.empty() && current(), values::Rhino_error::missing);
            })
            .transform([&list] { redraw(list); });
    });
}

namespace {

auto adopt(List& list, List_snapshot next, Clock::time_point now) -> void {
    const Rows& rows = *next.rows;
    const Rows& prior = *list.rows;
    auto edit = list.editing.lock();
    const auto mapped = [&](std::uint32_t part) { return rows.part_index(prior.parts[part].id); };
    next.interaction.hovered = list.interaction.hovered.and_then(mapped);
    next.interaction.focused = list.interaction.focused.and_then(mapped);
    next.interaction.pressed = next.interaction.pressed.and_then(
        [&](const Press& held) { return mapped(held.part).transform([&](std::uint32_t part) { return Press{.part = part, .faulted = held.faulted, .hold = held.hold}; }); });
    auto parts = edit ? edit->parts | std::views::transform(mapped) | std::views::join | std::ranges::to<std::flat_multiset<std::uint32_t>>() : std::flat_multiset<std::uint32_t>{};
    const bool hidden = magic_enum::enum_flags_test(rows.presence, rhino_presence_flags_hidden);
    auto departure = hidden ? std::nullopt : departure_of(list, rows, now);
    std::ranges::for_each(indices_of(rows.primitives), [&](std::uint32_t primitive) {
        std::ranges::for_each(as<rhino_burst>(rows.primitives[primitive]), [&](const rhino_burst& burst) {
            const auto owner = rows.owners[primitive];
            const auto started = list.rows->part_index(rows.parts[owner].id).and_then([&](std::uint32_t previous) -> std::optional<Clock::time_point> {
                const auto found = list.bursts.find({previous, burst.seed});
                return found == list.bursts.end() ? std::nullopt : std::optional{found->second};
            });
            const auto start = started.value_or(now);
            next.bursts.try_emplace(std::array{owner, burst.seed}, start);
            next.settled = std::max(next.settled, Clock::after(start, burst.span));
        });
    });
    const auto continuing = [&](std::uint32_t part) {
        return mapped(part).and_then([&](std::uint32_t to) { return same_group(prior, part, rows, to) && prior.facts[part].drawn == rows.facts[to].drawn ? std::optional{to} : std::nullopt; });
    };
    const auto choice = [&](const auto& held) -> std::optional<std::pair<Candidate_key, std::uint32_t>> {
        const auto& [key, option] = held;
        return continuing(key.part).and_then([&](std::uint32_t to) -> std::optional<std::pair<Candidate_key, std::uint32_t>> {
            const auto previous = prior.parts[key.part].primitives;
            const auto current = rows.parts[to].primitives;
            const bool readout = key.claim == Claim::readout;
            const auto primitive = readout ? key.primitive : current.first + (key.primitive - previous.first);
            return readout || (contains(previous, key.primitive) && contains(current, primitive))
                       ? std::optional{std::pair{Candidate_key{.claim = key.claim, .part = to, .primitive = primitive, .run = key.run}, option}}
                       : std::nullopt;
        });
    };
    const auto pair = [&](const std::array<std::uint32_t, 2>& place) {
        return mapped(place.front()).and_then([&](std::uint32_t first) { return mapped(place.back()).transform([&](std::uint32_t last) { return std::array{first, last}; }); });
    };
    const auto unchanged = [&](std::uint32_t primitive) {
        const auto part = prior.owners[primitive];
        return continuing(part)
            .transform([&](std::uint32_t to) { return rows.parts[to].primitives.first == prior.parts[part].primitives.first && contains(rows.parts[to].primitives, primitive); })
            .value_or(false);
    };
    decltype(list.evaluations) entering;
    const auto published = [](const auto& position) static { return static_cast<bool>(position->published); };
    std::vector<std::tuple<std::list<Evaluation>::iterator, std::list<Evaluation>::iterator, std::shared_ptr<const List_snapshot>>> prepared;
    std::ranges::for_each(std::views::iota(list.evaluations.begin(), list.evaluations.end()) | std::views::filter(published), [&](auto position) {
        const Evaluation& held = *position;
        Evaluation& warm = entering.emplace_back();
        warm.viewport = held.viewport;
        warm.view.document = held.view.document;
        warm.view.id = held.view.id;
        const auto prior_choices = held.choices();
        std::ranges::for_each(prior_choices | std::views::transform(choice) | std::views::join, [&](const auto& picked) { warm.chosen.insert(picked); });
        std::ranges::for_each(held.taken | std::views::transform(pair) | std::views::join | std::views::filter([&](const auto& place) { return rows.places.contains(place); }),
            [&](const auto& place) { warm.taken.insert(place); });
        const auto left = [&] {
            List_snapshot frozen = *held.published;
            frozen.left = now;
            return std::make_shared<const List_snapshot>(std::move(frozen));
        };
        prepared.emplace_back(position, std::prev(entering.end()), departure ? left() : nullptr);
    });
    list.departures.reserve(list.departures.size() + static_cast<std::size_t>(departure.has_value()));
    std::erase_if(list.departures, [now, hidden](const Departure& held) { return hidden || held.until <= now; });
    std::ranges::for_each(prepared, [&](auto& saved) {
        auto& [position, warm, left] = saved;
        Evaluation& held = *position;
        held.bounds.reset();
        held.prepared.reset();
        held.published = std::move(left);
        const auto retire = [&] { departure->evaluations.splice(departure->evaluations.end(), list.evaluations, position); };
        const auto reuse = [&] {
            held.frame.reset();
            held.chosen.swap(warm->chosen);
            held.taken.swap(warm->taken);
            held.candidates.clear();
            std::ranges::for_each(indices_of(held.built) | std::views::filter(std::not_fn(unchanged)), [&](std::uint32_t primitive) { held.built[primitive] = {}; });
            entering.splice(entering.erase(warm), list.evaluations, position);
        };
        departure ? retire() : reuse();
    });
    list.evaluations.swap(entering);
    std::ranges::for_each(departure, [&](Departure& held) { list.departures.push_back(std::move(held)); });
    list.measurements.clear();
    std::ranges::for_each(borrowed(edit.get()), [&](Active_edit& active) { active.parts.swap(parts); });
    edit.reset();
    list.pending.reset();
    static_cast<List_snapshot&>(list) = std::move(next);
    notify_redefinition(list, now);
}

}

auto settle(List& list, Clock::time_point now) -> void {
    const auto next = list.pending;
    auto successor = next && keeps(list, *next) ? std::optional{successor_of(list, next)} : std::nullopt;
    std::ranges::for_each(successor, [&list, now](List_snapshot& snapshot) { adopt(list, std::move(snapshot), now); });
}

auto define(List& list, Rows rows, Clock::time_point now) -> void {
    auto next = std::make_shared<const Rows>(std::move(rows));
    const auto defer = [&] { list.pending = std::move(next); };
    keeps(list, *next) ? adopt(list, successor_of(list, next), now) : defer();
}

// --- [EVALUATION_CACHE]

auto Departure::shown_in(const View& view) -> std::optional<Evaluation&> {
    const auto found =
        std::ranges::find_if(evaluations, [&view](const Evaluation& held) { return held.published && held.viewport == view.serial && held.view.id == view.id && held.view.document == view.document; });
    return found == evaluations.end() ? std::nullopt : std::optional<Evaluation&>{*found};
}

auto List::evaluation(unsigned int serial, bool full) & [[clang::lifetimebound]] -> std::optional<Evaluation&> {
    const auto found = std::ranges::find_last_if(evaluations,
        [this, serial, full](const Evaluation& held) { return held.viewport == serial && held.complete == full && (serial == 0U || full || (held.published && held.published->defined == defined)); });
    return found.empty() ? std::nullopt : std::optional<Evaluation&>{found.front()};
}

auto List::discard_pipeline_evaluations(unsigned int serial) -> void {
    const auto discard = [serial](const Evaluation& evaluation) { return evaluation.frame && evaluation.frame->pipeline == serial; };
    const auto remove = [&] {
        std::erase_if(evaluations, discard);
        std::erase_if(measurements, discard);
        std::ranges::for_each(departures, [&](Departure& departure) { std::erase_if(departure.evaluations, discard); });
        std::erase_if(departures, [](const Departure& departure) static { return departure.evaluations.empty(); });
    };
    read_depth() == 0U ? remove() : readers.retired_pipelines_.push_back(serial);
}

auto List::finish_read(Clock::time_point now) noexcept -> void {
    const auto conclude = [&] {
        nested_evaluations.clear();
        std::ranges::for_each(std::exchange(readers.retired_pipelines_, {}), [this](unsigned int serial) { discard_pipeline_evaluations(serial); });
        const auto adopt_pending = [owner = state, key = handle, now, clock = Clock::now] {
            const auto dispatched = std::invoke(clock);
            const values::Protected_region region;
            std::ranges::for_each(access_of(owner, key), [&](const List_access& target) {
                target.list->readers.adoption_queued_ = false;
                settle(*target.list, std::max(now, dispatched));
            });
        };
        return pending && !readers.adoption_queued_ ? std::optional{adopt_pending} : std::nullopt;
    };
    const auto due = --readers.depth_ == 0U ? conclude() : std::nullopt;
    std::ranges::for_each(due, [this](const auto& work) {
        values::contain([&] {
            values::post(work);
            readers.adoption_queued_ = true;
        });
    });
}

// --- [QUERIES]

auto presentation(const List& list, const CRhinoViewport& view) -> rhino_display_presentation {
    const values::Protected_region region;
    const auto state = lock_scene(list.state);
    const bool attached = state && std::ranges::any_of(hosts_of(*state, list.handle) | std::views::values, [&](const auto& host) { return host->attached(view); });
    const bool present = (list.rows->presence & (rhino_presence_flags_hidden | rhino_presence_flags_disabled)) == 0U;
    const bool authored = std::ranges::any_of(list.rows->parts, [&](const rhino_part& part) { return belongs_to(part, view.ViewportId()); });
    const bool live = attached && present && authored && hosted(*state, list.handle, view, &Host::shows);
    return {
        .definition = list.defined,
        .viewport_serial = view.RuntimeSerialNumber(),
        .flags = values::held_flags(std::array{
            values::Row{.encoded = rhino_display_presentation_flags_attached, .decoded = attached},
            values::Row{.encoded = rhino_display_presentation_flags_live, .decoded = live},
            values::Row{.encoded = rhino_display_presentation_flags_staged, .decoded = static_cast<bool>(list.pending)}
        })
    };
}

}
