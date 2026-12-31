#pragma once

#include <concepts>
#include <cstddef>
#include <expected>
#include <functional>
#include <optional>
#include <ranges>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "overloaded.hxx"

namespace data::outcomes {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Value>
concept Outcome = std::same_as<Value, std::expected<typename Value::value_type, typename Value::error_type>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RANGES]

struct Unplaced {
    static constexpr auto operator()(auto refusal, std::size_t) { return refusal; }
};

template <std::ranges::input_range Rows,
    std::movable State,
    typename Step,
    typename Place = Unplaced,
    Outcome Result = std::remove_cvref_t<std::invoke_result_t<Step&, State, std::ranges::range_reference_t<Rows>>>,
    typename Refusal = std::invoke_result_t<Place&, typename Result::error_type, std::size_t>>
    requires std::convertible_to<typename Result::value_type, State>
constexpr auto fold(Rows&& rows, State state, Step step, Place place = {}) -> std::expected<State, Refusal> {
    std::expected<State, Refusal> held{std::in_place, std::move(state)};
    std::size_t index{};
    for (auto&& row : std::forward<Rows>(rows)) {
        held =
            std::invoke(step, *std::move(held), std::forward<decltype(row)>(row)).transform_error([&](auto&& refusal) { return std::invoke(place, std::forward<decltype(refusal)>(refusal), index); });
        if (!held) {
            return held;
        }
        ++index;
    }
    return held;
}

template <std::ranges::input_range Rows, typename Step = std::identity, typename Place = Unplaced>
    requires Outcome<std::remove_cvref_t<std::invoke_result_t<Step&, std::ranges::range_reference_t<Rows>>>>
constexpr auto each(Rows&& rows, Step step = {}, Place place = {}) {
    const auto advance = [&step](std::monostate, auto&& row) { return std::invoke(step, std::forward<decltype(row)>(row)).transform([](auto&&...) static { return std::monostate{}; }); };
    return fold(std::forward<Rows>(rows), std::monostate{}, advance, std::move(place)).transform([](std::monostate) static {});
}

template <std::ranges::input_range Rows,
    typename Decode = std::identity,
    typename Place = Unplaced,
    Outcome Result = std::remove_cvref_t<std::invoke_result_t<Decode&, std::ranges::range_reference_t<Rows>>>>
constexpr auto traverse(Rows&& rows, Decode decode = {}, Place place = {}) {
    constexpr Overloaded known{[](std::ranges::sized_range auto& sized) static { return static_cast<std::size_t>(std::ranges::size(sized)); }, [](auto&) static { return 0UZ; }};
    std::vector<typename Result::value_type> values;
    values.reserve(known(rows));
    return each(
        std::forward<Rows>(rows),
        [&](auto&& row) { return std::invoke(decode, std::forward<decltype(row)>(row)).transform([&values](auto&& value) { values.emplace_back(std::forward<decltype(value)>(value)); }); },
        std::move(place))
        .transform([&values] { return std::move(values); });
}

// --- [STATES]

template <std::movable State, std::invocable<State> Step>
    requires std::same_as<std::invoke_result_t<Step&, State>, std::optional<State>>
constexpr auto walk(State state, Step step) -> void {
    std::optional<State> current{std::move(state)};
    while (current) {
        current = std::invoke(step, *std::move(current));
    }
}

template <std::movable State, std::invocable<const State&> Step>
    requires std::same_as<std::invoke_result_t<Step&, const State&>, std::optional<State>>
constexpr auto iterate(State state [[clang::lifetimebound]], Step step) -> State {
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
