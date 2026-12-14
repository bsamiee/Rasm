#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/core/decoding.hpp"
#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"

namespace rasm::rhino::scene {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto redraw(const List& list) -> void {
    auto views = list.evaluations
                 | std::views::transform([](const Evaluation& evaluation) { return borrowed(CRhinoViewport::FromRuntimeSerialNumber(evaluation.viewport)); })
                 | std::views::join
                 | std::views::transform([](const CRhinoViewport& viewport) { return borrowed(viewport.ParentView()); })
                 | std::views::join;
    std::ranges::for_each(views, [](CRhinoView& view) { view.Redraw(); });
}

auto redraw(const Host& host) -> void {
    ON_SimpleArray<unsigned int> serials;
    CRhinoView::GetViewList(CRhinoDoc::NullRuntimeSerialNumber, serials);
    auto views = serials
                 | std::views::transform([](unsigned int serial) { return borrowed(CRhinoView::FromRuntimeSerialNumber(serial)); })
                 | std::views::join
                 | std::views::filter([&](const CRhinoView& view) { return host.shows(view.ActiveViewport()); });
    std::ranges::for_each(views, [](CRhinoView& view) { view.Redraw(); });
}

auto ease(List& list, std::uint32_t first, std::span<const double> values, const rasm_rhino_transition& transition, Clock::time_point now) -> std::expected<void, Refusal> {
    return require(std::in_range<std::uint32_t>(values.size()) && holds(list.values.size(), {.first = first, .count = static_cast<std::uint32_t>(values.size())}), Refusal::out_of_range)
        .and_then([&] { return require(std::ranges::all_of(values, [](double value) static { return std::isfinite(value); }), Refusal::invalid); })
        .transform([&] {
            const auto edit = list.editing.lock();
            const auto moves = [&](const auto& entry) {
                const auto [component, target] = entry;
                const Value& value = list.values[component];
                return (!edit || !edit->components.contains(component)) && !(equal(value.current, target) && equal(value.requested, target) && equal(value.initial, target));
            };
            const auto moved = std::views::zip(std::views::iota(first), values) | std::views::filter(moves) | std::views::keys | std::ranges::to<std::vector>();
            std::ranges::for_each(moved, [&](std::uint32_t component) {
                Value& value = list.values[component];
                const double target = values[component - first];
                value = Value{
                    .current = transition.seconds > 0.0 ? value.current : target,
                    .initial = target,
                    .requested = target,
                    .from = value.current,
                    .changed = now,
                    .transition = transition,
                };
            });
            const auto settled = moved.empty() ? std::nullopt : std::optional{Clock::after(now, std::max(list.rows->longest_transition, transition.seconds))};
            std::ranges::for_each(settled, [&list](Clock::time_point at) {
                list.revision += 1U;
                list.settled = std::max(list.settled, at);
                redraw(list);
            });
        });
}

auto track(List& list, std::uint32_t component, double current, double requested) noexcept -> void {
    Value& value = list.values[component];
    value.current = current;
    value.requested = requested;
    value.from = current;
    value.transition.seconds = 0.0;
    list.revision += 1U;
}

auto hold(List& list) noexcept -> void {
    std::ranges::for_each(list.values, [](Value& value) {
        value.initial = value.current;
        value.requested = value.current;
    });
    list.revision += 1U;
}

auto base_of(const List& list, const Evaluation& evaluation) -> Drag_base {
    return Drag_base{
        .snapshot =
            List_snapshot{
                .rows = list.rows,
                .values = list.values | std::views::transform([](const Value& value) {
                    return Value{.current = value.current, .initial = value.current, .requested = value.current, .from = value.current};
                }) | std::ranges::to<std::vector>(),
                .interaction = list.interaction,
            },
        .evaluation =
            Evaluation{
                .memos = std::vector<Memo>(evaluation.memos.size()),
                .stack = std::vector<double>(evaluation.stack.size()),
                .placements = evaluation.placements,
                .cell_inverses = evaluation.cell_inverses,
                .tracks = decltype(Evaluation::tracks)(evaluation.tracks.size()),
                .screen = evaluation.screen,
                .revision = evaluation.revision,
                .dpi = evaluation.dpi,
                .point_size = evaluation.point_size,
                .viewport = evaluation.viewport,
            },
    };
}

auto restore(List& list) noexcept -> void {
    std::ranges::for_each(list.values, [](Value& value) {
        value.current = value.initial;
        value.requested = value.initial;
        value.from = value.initial;
        value.transition.seconds = 0.0;
    });
    list.revision += 1U;
}

auto mark(List& list, std::uint32_t part, Mark_state marked) noexcept -> void { list.revision += std::exchange(list.marked[part], marked) == marked ? 0U : 1U; }

auto enter(List& list, const Interaction& next, Clock::time_point now) -> void {
    const Rows& rows = *list.rows;
    auto regrouped = std::array{list.interaction.held(), list.interaction.hovered, next.held(), next.hovered}
                     | std::views::join
                     | std::views::transform([&rows](std::uint32_t part) -> const std::vector<std::uint32_t>& { return rows.facts[rows.parts[part].group].members; })
                     | std::views::join;
    std::ranges::for_each(regrouped, [&](std::uint32_t part) {
        std::ranges::for_each(change_of(list, part, state_of(list, part, list.interaction), state_of(list, part, next), now), std::bind_front(record, std::ref(list), part));
    });
    list.revision += std::exchange(list.interaction, next) == next ? 0U : 1U;
    settle(list);
}

auto set_list_values(State& state, rasm_rhino_handle handle, std::uint32_t first, std::span<const double> given, rasm_rhino_transition transition, Clock::time_point now)
    -> std::expected<void, Refusal> {
    return state.lists.find(handle).and_then(
        [&](std::shared_ptr<List>& held_list) { return transition_of(transition).and_then([&](const rasm_rhino_transition& checked) { return ease(*held_list, first, given, checked, now); }); });
}

auto read_list_bounds(State& state, rasm_rhino_handle handle, Clock::time_point now) -> std::expected<rasm_rhino_bounding_box, Refusal> {
    return state.lists.find(handle).transform([now](const std::shared_ptr<List>& held_list) { return std::bit_cast<rasm_rhino_bounding_box>(bounds_of(*held_list, std::nullopt, now)); });
}

}
