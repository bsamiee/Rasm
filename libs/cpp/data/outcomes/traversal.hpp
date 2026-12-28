#pragma once

#include <concepts>
#include <cstddef>
#include <expected>
#include <functional>
#include <iterator>
#include <optional>
#include <ranges>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "overloaded.hpp"

namespace data::outcomes {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Value>
concept Outcome = requires {
    typename Value::value_type;
    typename Value::error_type;
} && std::same_as<Value, std::expected<typename Value::value_type, typename Value::error_type>>;

struct Unplaced {
    static constexpr auto operator()(auto refusal, std::size_t) { return refusal; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RANGES]

template <std::ranges::input_range Rows,
    std::movable State,
    typename Step,
    typename Place = Unplaced,
    Outcome Result = std::remove_cvref_t<std::invoke_result_t<Step&, State, std::ranges::range_reference_t<Rows>>>,
    typename Refusal = std::invoke_result_t<Place&, typename Result::error_type, std::size_t>>
    requires std::convertible_to<typename Result::value_type, State>
constexpr auto fold(Rows&& rows, State state, Step step, Place place = {}) -> std::expected<State, Refusal> {
    auto source = std::views::all(std::forward<Rows>(rows));
    auto row = std::ranges::begin(source);
    const auto last = std::ranges::end(source);
    std::expected<State, Refusal> held{std::in_place, std::move(state)};
    std::size_t at{};
    while (held && row != last) {
        held = std::invoke(step, *std::move(held), *row).transform_error([&](auto&& refusal) { return std::invoke(place, std::forward<decltype(refusal)>(refusal), at); });
        std::ranges::advance(row, held ? 1 : 0);
        ++at;
    }
    return held;
}

template <std::ranges::input_range Rows, typename Step, typename Place = Unplaced, Outcome Result = std::remove_cvref_t<std::invoke_result_t<Step&, std::ranges::range_reference_t<Rows>>>>
constexpr auto each(Rows&& rows, Step step, Place place = {}) -> std::expected<void, std::invoke_result_t<Place&, typename Result::error_type, std::size_t>> {
    return fold(
        std::forward<Rows>(rows),
        std::monostate{},
        [&step](std::monostate, auto&& row) { return std::invoke(step, std::forward<decltype(row)>(row)).transform([](auto&&...) static { return std::monostate{}; }); },
        std::move(place))
        .transform([](std::monostate) static {});
}

template <std::ranges::input_range Rows,
    typename Decode = std::identity,
    typename Place = Unplaced,
    Outcome Result = std::remove_cvref_t<std::invoke_result_t<Decode&, std::ranges::range_reference_t<Rows>>>>
constexpr auto traverse(Rows&& rows, Decode decode = {}, Place place = {})
    -> std::expected<std::vector<typename Result::value_type>, std::invoke_result_t<Place&, typename Result::error_type, std::size_t>> {
    constexpr Overloaded known{[](std::ranges::sized_range auto& sized) static { return static_cast<std::size_t>(std::ranges::size(sized)); }, [](auto&) static { return 0UZ; }};
    std::vector<typename Result::value_type> values;
    values.reserve(known(rows));
    return fold(
        std::forward<Rows>(rows),
        std::move(values),
        [&decode](std::vector<typename Result::value_type> held, auto&& row) {
            return std::invoke(decode, std::forward<decltype(row)>(row)).transform([&held](auto&& value) {
                held.emplace_back(std::forward<decltype(value)>(value));
                return std::move(held);
            });
        },
        std::move(place));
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
