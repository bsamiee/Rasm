#pragma once

#include <stdckdint.h>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "errors.hpp"

namespace rhino::values {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Value>
concept Outcome = requires { typename Value::value_type; } && std::same_as<Value, std::expected<typename Value::value_type, Rhino_error>>;

template <typename Value, typename... Cases>
concept One_of = (std::same_as<std::remove_cvref_t<Value>, Cases> || ...);

template <typename Interface, typename Sdk>
concept Same_layout = sizeof(Interface) == sizeof(Sdk) && alignof(Interface) == alignof(Sdk) && std::is_trivially_copyable_v<Interface>;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OUTCOMES]

template <typename Value>
constexpr auto present(Value* _Nullable found [[clang::lifetimebound]], Rhino_error refusal) noexcept -> std::expected<std::reference_wrapper<Value>, Rhino_error> {
    return found == nullptr ? std::unexpected{refusal} : std::expected<std::reference_wrapper<Value>, Rhino_error>{std::in_place, *found};
}

template <typename Value>
    requires(!std::is_reference_v<Value>)
constexpr auto present(std::optional<Value> found, Rhino_error refusal) noexcept(std::is_nothrow_move_constructible_v<Value>) -> std::expected<Value, Rhino_error> {
    return found ? std::expected<Value, Rhino_error>{std::in_place, std::move(*found)} : std::unexpected{refusal};
}

template <typename Value>
constexpr auto present(std::optional<Value&> found, Rhino_error refusal) noexcept {
    return found ? std::expected<std::reference_wrapper<Value>, Rhino_error>{std::in_place, *found} : std::unexpected{refusal};
}

template <typename Given, typename Decode, typename Decoded = std::invoke_result_t<Decode&, decltype(*std::declval<const std::optional<Given>&>())>, typename Value = Decoded::value_type>
constexpr auto decode_optional(const std::optional<Given>& given, Decode decode) -> std::expected<std::optional<Value>, typename Decoded::error_type> {
    return given ? std::invoke(decode, *given).transform([](auto&& decoded) static { return std::optional<Value>{std::forward<decltype(decoded)>(decoded)}; })
                 : std::expected<std::optional<Value>, typename Decoded::error_type>{};
}

constexpr auto require(bool holds, Rhino_error refusal) noexcept -> std::expected<void, Rhino_error> { return holds ? std::expected<void, Rhino_error>{} : std::unexpected{refusal}; }

template <std::move_constructible Out, std::invocable<Out&> Fill>
    requires std::convertible_to<std::invoke_result_t<Fill&, Out&>, bool>
constexpr auto filled(Out seed, Rhino_error refusal, Fill fill) -> std::expected<Out, Rhino_error> {
    return require(std::invoke(fill, seed), refusal).transform([&seed] { return std::move(seed); });
}

// --- [REPORTS]

template <typename Report>
    requires std::is_trivially_copyable_v<Report>
auto cleared(Report* _Nullable slot [[clang::lifetimebound]], std::type_identity_t<Report> blank = {}) noexcept -> std::optional<Report&> {
    const auto held = data::outcomes::borrowed(slot);
    std::ranges::for_each(held, [&blank](Report& report) noexcept { report = blank; });
    return held;
}

template <typename Step>
auto naming(std::int32_t& refused [[clang::lifetimebound]], Step step) {
    return [&refused, step = std::move(step), next = std::int32_t{}](auto&&... given) mutable {
        const auto at = next++;
        return std::invoke(step, std::forward<decltype(given)>(given)...).transform_error([&refused, at](Rhino_error cause) {
            refused = at;
            return cause;
        });
    };
}

// --- [ELEMENTS]

template <std::integral Count>
constexpr auto bounded_count(std::integral auto count) noexcept -> std::expected<Count, Rhino_error> {
    return std::cmp_greater_equal(count, 0) && std::in_range<Count>(count) ? std::expected<Count, Rhino_error>{static_cast<Count>(count)} : std::unexpected{Rhino_error::out_of_range};
}

template <typename Element>
auto elements_of(Element* _Nullable first [[clang::lifetimebound]], std::size_t count) noexcept -> std::expected<std::span<Element>, Rhino_error> {
    const auto address = std::bit_cast<std::uintptr_t>(first);
    const auto available = std::numeric_limits<std::uintptr_t>::max() - address;
    constexpr auto distance = static_cast<std::uintptr_t>(std::numeric_limits<std::ptrdiff_t>::max());
    return require(count == 0U || (first != nullptr && address % alignof(Element) == 0U), Rhino_error::invalid)
        .and_then([=] { return require(count <= std::min(distance, available) / sizeof(Element), Rhino_error::out_of_range); })
        .transform([=] { return count == 0U ? std::span<Element>{} : std::views::counted(first, static_cast<std::ptrdiff_t>(count)); });
}

inline auto bytes_of(const void* _Nullable first [[clang::lifetimebound]], std::size_t length) noexcept -> std::expected<std::span<const std::byte>, Rhino_error> {
    return elements_of(static_cast<const std::byte*>(first), length);
}

template <std::ranges::input_range Factors, std::integral Count = std::ranges::range_value_t<Factors>>
    requires std::integral<std::ranges::range_value_t<Factors>>
constexpr auto product_of(Factors&& factors, Count seed = 1) -> std::expected<Count, Rhino_error> {
    return data::outcomes::fold(std::forward<Factors>(factors), seed, [](Count held, std::ranges::range_value_t<Factors> factor) static {
        return filled(Count{}, Rhino_error::out_of_range, [held, factor](Count& product) { return !ckd_mul(&product, held, factor); });
    });
}

template <typename Left, std::size_t LeftSize, typename Right, std::size_t RightSize>
auto disjoint(std::span<Left, LeftSize> left, std::span<Right, RightSize> right) noexcept -> bool {
    const auto left_start = std::bit_cast<std::uintptr_t>(left.data());
    const auto right_start = std::bit_cast<std::uintptr_t>(right.data());
    return left.empty() || right.empty() || (left_start < right_start ? right_start - left_start >= left.size_bytes() : left_start - right_start >= right.size_bytes());
}

// --- [AGGREGATES]

template <typename... Values>
constexpr auto all(const std::expected<Values, Rhino_error>&... parts) noexcept -> std::expected<void, Rhino_error> {
    return data::outcomes::each(std::array<std::expected<void, Rhino_error>, sizeof...(Values)>{parts.transform([](const auto&...) static noexcept {})...}, std::identity{});
}

template <typename Build, typename... Values>
    requires std::invocable<Build&, Values...>
constexpr auto build_from(Build build, std::expected<Values, Rhino_error>... parts) {
    return all(parts...).transform([&] { return std::invoke(build, *std::move(parts)...); });
}

template <typename Build, typename... Values>
    requires std::invocable<Build&, Values...> && Outcome<std::invoke_result_t<Build&, Values...>>
constexpr auto build_from(Build build, std::expected<Values, Rhino_error>... parts) {
    return all(parts...).and_then([&] { return std::invoke(build, *std::move(parts)...); });
}

}
