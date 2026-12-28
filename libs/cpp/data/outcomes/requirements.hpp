#pragma once

#include <array>
#include <concepts>
#include <expected>
#include <functional>
#include <optional>
#include <type_traits>
#include <utility>

#include "borrowed.hpp"
#include "traversal.hpp"

namespace data::outcomes {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONDITIONS]

template <typename Error>
    requires(!std::invocable<Error>)
constexpr auto require(bool holds, Error refusal) noexcept(std::is_nothrow_move_constructible_v<Error>) -> std::expected<void, Error> {
    return holds ? std::expected<void, Error>{} : std::unexpected{std::move(refusal)};
}

template <std::invocable Otherwise, typename Error = std::remove_cvref_t<decltype(std::declval<std::invoke_result_t<Otherwise>>().error())>>
constexpr auto require(bool holds, Otherwise otherwise) -> std::expected<void, Error> {
    return holds ? std::expected<void, Error>{} : std::expected<void, Error>{std::invoke(std::move(otherwise))};
}

template <std::move_constructible Out, std::invocable<Out&> Fill, typename Error>
    requires std::convertible_to<std::invoke_result_t<Fill&, Out&>, bool>
constexpr auto filled(Out seed, Error refusal, Fill fill) -> std::expected<Out, Error> {
    return require(std::invoke(fill, seed), std::move(refusal)).transform([&seed] { return std::move(seed); });
}

// --- [ABSENCE]

template <typename Value, typename Error, typename Held = std::conditional_t<std::is_reference_v<Value>, std::reference_wrapper<std::remove_reference_t<Value>>, Value>>
    requires(!std::invocable<Error>)
constexpr auto present(std::optional<Value> found, Error refusal) noexcept(std::is_nothrow_move_constructible_v<Held> && std::is_nothrow_move_constructible_v<Error>) -> std::expected<Held, Error> {
    return found ? std::expected<Held, Error>{std::in_place, *std::move(found)} : std::unexpected{std::move(refusal)};
}

template <typename Value, std::invocable Otherwise, Outcome Result = std::remove_cvref_t<std::invoke_result_t<Otherwise>>>
    requires std::constructible_from<typename Result::value_type, Value>
constexpr auto present(std::optional<Value> found, Otherwise otherwise) -> Result {
    return found ? Result{std::in_place, *std::move(found)} : std::invoke(std::move(otherwise));
}

template <typename Value, typename Error>
constexpr auto present(Value* _Nullable found [[clang::lifetimebound]], Error refusal) noexcept(std::is_nothrow_move_constructible_v<Error>) -> std::expected<std::reference_wrapper<Value>, Error> {
    return present(borrowed(found), std::move(refusal));
}

template <typename Given, typename Decode, Outcome Decoded = std::invoke_result_t<Decode&, decltype(*std::declval<const std::optional<Given>&>())>, typename Value = Decoded::value_type>
constexpr auto decode_optional(const std::optional<Given>& given, Decode decode) -> std::expected<std::optional<Value>, typename Decoded::error_type> {
    return given ? std::invoke(decode, *given).transform([](auto&& decoded) static { return std::optional<Value>{std::forward<decltype(decoded)>(decoded)}; })
                 : std::expected<std::optional<Value>, typename Decoded::error_type>{};
}

// --- [PARTS]

template <typename Error, typename... Values>
constexpr auto all(const std::expected<Values, Error>&... parts) noexcept(std::is_nothrow_copy_constructible_v<Error>) -> std::expected<void, Error> {
    return each(std::array<std::expected<void, Error>, sizeof...(Values)>{parts.transform([](const auto&...) static noexcept {})...}, std::identity{});
}

template <typename Error, typename Build, typename... Values>
    requires std::invocable<Build&, Values...>
constexpr auto build_from(Build build, std::expected<Values, Error>... parts) {
    return all<Error>(parts...).transform([&] { return std::invoke(build, *std::move(parts)...); });
}

template <typename Error, typename Build, typename... Values>
    requires std::invocable<Build&, Values...> && Outcome<std::invoke_result_t<Build&, Values...>>
constexpr auto build_from(Build build, std::expected<Values, Error>... parts) {
    return all<Error>(parts...).and_then([&] { return std::invoke(build, *std::move(parts)...); });
}

}
