#pragma once

#include <algorithm>
#include <concepts>
#include <cstddef>
#include <expected>
#include <functional>
#include <iterator>
#include <optional>
#include <ranges>
#include <type_traits>
#include <utility>
#include <vector>

#include "overloaded.hpp"

namespace data::outcomes {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Value>
concept Outcome = requires {
    typename Value::value_type;
    typename Value::error_type;
} && std::same_as<Value, std::expected<typename Value::value_type, typename Value::error_type>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RANGES]

template <std::ranges::input_range Rows, typename Step, Outcome Result = std::remove_cvref_t<std::invoke_result_t<Step&, std::ranges::range_reference_t<Rows>>>>
    requires std::default_initializable<Result>
constexpr auto each(Rows&& rows, Step step) -> Result {
    auto&& source = std::forward<Rows>(rows);
    auto row = std::ranges::begin(source);
    const auto last = std::ranges::end(source);
    Result result{};
    while (result && row != last) {
        result = std::invoke(step, *row).and_then([&row](auto&&...) {
            std::ranges::advance(row, 1);
            return Result{};
        });
    }
    return result;
}

template <std::ranges::input_range Rows, std::movable State, typename Step, Outcome Result = std::remove_cvref_t<std::invoke_result_t<Step&, State, std::ranges::range_reference_t<Rows>>>>
    requires std::assignable_from<State&, typename Result::value_type>
constexpr auto fold(Rows&& rows, State state, Step step) -> std::expected<State, typename Result::error_type> {
    return each(std::forward<Rows>(rows), [&](auto&& row) {
        return std::invoke(step, std::move(state), std::forward<decltype(row)>(row)).transform([&state](auto&& next) { state = std::forward<decltype(next)>(next); });
    }).transform([&state] { return std::move(state); });
}

template <std::ranges::input_range Rows, typename Decode = std::identity, Outcome Result = std::remove_cvref_t<std::invoke_result_t<Decode&, std::ranges::range_reference_t<Rows>>>>
constexpr auto traverse(Rows&& rows, Decode decode = {}) -> std::expected<std::vector<typename Result::value_type>, typename Result::error_type> {
    constexpr Overloaded known{[](std::ranges::sized_range auto& sized) static { return static_cast<std::size_t>(std::ranges::size(sized)); }, [](auto&) static { return 0UZ; }};
    std::vector<typename Result::value_type> values;
    values.reserve(known(rows));
    return each(std::forward<Rows>(rows), [&](auto&& row) {
        return std::invoke(decode, std::forward<decltype(row)>(row)).transform([&values](auto&& value) { values.emplace_back(std::forward<decltype(value)>(value)); });
    }).transform([&values] { return std::move(values); });
}

// --- [STATES]

template <std::movable State, std::invocable<const State&> Step>
    requires std::same_as<std::invoke_result_t<Step&, const State&>, std::optional<State>>
constexpr auto iterate(State state, Step step) -> State {
    while (auto next = std::invoke(step, std::as_const(state))) {
        state = *std::move(next);
    }
    return state;
}

template <std::movable State, std::invocable<const State&> Step, Outcome Result = std::invoke_result_t<Step&, const State&>>
    requires std::same_as<typename Result::value_type, std::optional<State>>
constexpr auto iterate(State state, Step step) -> std::expected<State, typename Result::error_type> {
    auto next = std::invoke(step, std::as_const(state));
    while (next && *next) {
        state = **std::move(next);
        next = std::invoke(step, std::as_const(state));
    }
    return std::move(next).transform([&state](const std::optional<State>&) { return std::move(state); });
}

}
