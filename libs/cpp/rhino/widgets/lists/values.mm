#include "values.hpp"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <expected>
#include <flat_set>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/traversal.hpp"
#include "evaluations.hpp"
#include "lists.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/styles/transitions.hpp"
#include "rows.hpp"
#include "scenes.hpp"

using data::outcomes::traverse;

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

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
        return values::present(list.rows->component_index(row.component), values::Rhino_error::missing).and_then([&](std::uint32_t component) {
            return values::all(values::require(std::isfinite(row.value) && distinct.insert(component).second, values::Rhino_error::invalid),
                values::require((!edit || !edit->components.contains(component)) && (initial || list.values[component].external), values::Rhino_error::declined))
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

auto sample(List& list, const rhino_value_samples& input, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return values::build_from(
        [&](rhino_value_sample_kind kind, std::span<const rhino_value_sample> rows) -> std::expected<bool, values::Rhino_error> {
            switch (kind) {
            case rhino_value_sample_kind_initial:
            case rhino_value_sample_kind_requested:
                return external_values(list, rows, kind == rhino_value_sample_kind_initial);
            case rhino_value_sample_kind_released:
                return values::require(rows.empty(), values::Rhino_error::invalid).transform([&] {
                    auto external = list.values | std::views::filter(&Value::external);
                    const bool releasing = !external.empty();
                    std::ranges::for_each(external, [](Value& value) static { value = value.rested(value.current); });
                    return releasing;
                });
            }
            __builtin_verbose_trap("drawing", "unrecognized value sample");
        },
        values::enumerator_of(input.kind),
        values::elements_of(input.rows, input.count))
        .transform([&](bool updated) {
            const auto until = updated ? std::optional{Clock::after(now, list.rows->longest_transition)} : std::nullopt;
            std::ranges::for_each(until, [&list](Clock::time_point end) { changed(list, end); });
        });
}

}

auto ease(List& list, std::uint32_t first, std::span<const double> values, const rhino_transition& transition, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return values::require(
        std::in_range<std::uint32_t>(values.size()) && holds(list.values.size(), {.first = first, .count = static_cast<std::uint32_t>(values.size())}), values::Rhino_error::out_of_range)
        .and_then([&] { return values::require(std::ranges::all_of(values, [](double value) static { return std::isfinite(value); }), values::Rhino_error::invalid); })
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

auto set_list_values(
    const Scene& state, rhino_handle handle, std::uint32_t first, std::span<const double> given, rhino_transition transition, Clock::time_point now, std::optional<const rhino_value_samples&> sampled)
    -> std::expected<void, values::Rhino_error> {
    return state.lists.copy(handle).and_then([&](const std::shared_ptr<List>& held_list) {
        return sampled ? values::require(first == 0U && given.empty(), values::Rhino_error::invalid).and_then([&] { return sample(*held_list, *sampled, now); })
                       : transition_of(transition).and_then([&](const rhino_transition& checked) { return ease(*held_list, first, given, checked, now); });
    });
}

}
