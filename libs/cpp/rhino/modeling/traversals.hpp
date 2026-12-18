#pragma once

#include <concepts>
#include <cstddef>
#include <expected>
#include <functional>
#include <optional>
#include <type_traits>
#include <vector>

namespace rhino::modeling {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename State, typename Step>
    requires std::is_trivially_destructible_v<State> && std::invocable<const Step&, State>
             && std::same_as<typename std::invoke_result_t<const Step&, State>::value_type, std::optional<State>>
auto converge(State state, const Step& step) -> std::expected<void, typename std::invoke_result_t<const Step&, State>::error_type> {
    const auto pending = std::invoke(step, state);
    if (!pending || !*pending) {
        return pending.transform([](const auto&) static noexcept {});
    }
    [[clang::musttail]] return converge(**pending, step);
}

template <std::copyable Node, std::invocable<Node> Step>
    requires std::invocable<const Step&, Node>
auto drain(std::vector<Node>& frontier, const Step& step) -> void {
    for (std::size_t cursor{}; cursor < frontier.size(); ++cursor) {
        const Node current = frontier[cursor];
        std::invoke(step, current);
    }
}

}
