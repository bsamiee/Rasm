#pragma once

#include <algorithm>
#include <concepts>
#include <cstddef>
#include <expected>
#include <functional>
#include <ranges>
#include <type_traits>
#include <vector>

namespace rhino::modeling {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Result, typename Step>
    requires std::same_as<Result, std::invoke_result_t<const Step&, typename Result::value_type::value_type>>
auto converge(Result pending, const Step& step) -> std::expected<void, typename Result::error_type> {
    return pending && *pending ? converge(std::invoke(step, **pending), step) : pending.transform([](const auto&) static noexcept {});
}

template <std::copyable Node, std::invocable<Node> Step>
auto drain(std::vector<Node>& frontier, const Step& step) -> void {
    const auto pending = std::views::iota(0UZ) | std::views::take_while([&frontier](std::size_t index) { return index < frontier.size(); });
    std::ranges::for_each(pending, [&](std::size_t index) { std::invoke(step, Node{frontier[index]}); });
}

}
