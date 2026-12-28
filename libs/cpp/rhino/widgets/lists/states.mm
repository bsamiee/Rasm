#include "states.hpp"

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <cstdint>
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "lists.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/styles/transitions.hpp"
#include "rows.hpp"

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

}
