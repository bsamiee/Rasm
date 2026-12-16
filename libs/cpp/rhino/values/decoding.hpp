#pragma once

#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>
#include <magic_enum/magic_enum_switch.hpp>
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
#include <vector>

#include "rhino/values/errors.hpp"
#include "rhino/values/records.h"

namespace rhino::values {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Value>
concept Outcome = requires { typename Value::value_type; } && std::same_as<Value, std::expected<typename Value::value_type, Rhino_error>>;

template <typename Value, typename... Cases>
concept One_of = (std::same_as<Value, Cases> || ...);

template <typename Interface, typename Sdk>
concept Same_layout = sizeof(Interface) == sizeof(Sdk) && alignof(Interface) == alignof(Sdk) && std::is_trivially_copyable_v<Interface>;

// --- [MODELS] --------------------------------------------------------------------------

template <typename... Cases>
struct Overloaded : Cases..., std::ranges::range_adaptor_closure<Overloaded<Cases...>> {
    using Cases::operator()...;
};

template <typename... Cases>
Overloaded(Cases...) -> Overloaded<Cases...>;

template <typename Encoded, typename Decoded>
struct Row {
    Encoded encoded;
    Decoded decoded;
};

template <typename Encoded, typename Decoded, std::size_t Count>
struct Correspondence {
    std::array<Row<Encoded, Decoded>, Count> rows;

    constexpr auto decode(Encoded value) const noexcept -> std::expected<Decoded, Rhino_error> {
        const auto found = std::ranges::find(rows, value, &Row<Encoded, Decoded>::encoded);
        return found == rows.end() ? std::unexpected{Rhino_error::invalid} : std::expected<Decoded, Rhino_error>{found->decoded};
    }

    constexpr auto encode(Decoded value) const noexcept -> std::optional<Encoded> {
        const auto found = std::ranges::find(rows, value, &Row<Encoded, Decoded>::decoded);
        return found == rows.end() ? std::nullopt : std::optional{found->encoded};
    }
};

template <typename Encoded, typename Decoded, std::same_as<Row<Encoded, Decoded>>... Rest>
Correspondence(Row<Encoded, Decoded>, Rest...) -> Correspondence<Encoded, Decoded, 1 + sizeof...(Rest)>;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [HOST_ANSWERS]

template <typename Value>
constexpr auto present(Value* _Nullable found [[clang::lifetimebound]], Rhino_error refusal) noexcept -> std::expected<std::reference_wrapper<Value>, Rhino_error> {
    return found == nullptr ? std::unexpected{refusal} : std::expected<std::reference_wrapper<Value>, Rhino_error>{*found};
}

template <typename Value>
    requires(!std::is_reference_v<Value>)
constexpr auto present(std::optional<Value> found, Rhino_error refusal) noexcept(std::is_nothrow_move_constructible_v<Value>) -> std::expected<Value, Rhino_error> {
    return found.transform([](Value& held) { return std::expected<Value, Rhino_error>{std::move(held)}; }).value_or(std::unexpected{refusal});
}

template <typename Value>
constexpr auto present(std::optional<Value&> found, Rhino_error refusal) noexcept -> std::expected<std::reference_wrapper<Value>, Rhino_error> {
    return found.transform([](Value& held) static noexcept { return std::expected<std::reference_wrapper<Value>, Rhino_error>{held}; }).value_or(std::unexpected{refusal});
}

template <typename Value>
constexpr auto borrowed(Value* _Nullable found [[clang::lifetimebound]]) noexcept -> std::optional<Value&> {
    return found == nullptr ? std::nullopt : std::optional<Value&>{*found};
}

template <typename Given, std::invocable<Given&> Decode, typename Decoded = std::invoke_result_t<Decode&, Given&>, typename Value = Decoded::value_type>
auto decode_optional(std::optional<Given&> given, Decode decode) -> std::expected<std::optional<Value>, typename Decoded::error_type> {
    return given ? std::invoke(decode, *given).transform([](Value decoded) { return std::optional<Value>{std::move(decoded)}; }) : std::expected<std::optional<Value>, typename Decoded::error_type>{};
}

constexpr auto require(bool holds, Rhino_error refusal) noexcept -> std::expected<void, Rhino_error> { return holds ? std::expected<void, Rhino_error>{} : std::unexpected{refusal}; }

template <std::move_constructible Out, std::invocable<Out&> Fill>
    requires std::convertible_to<std::invoke_result_t<Fill&, Out&>, bool>
auto filled(Out seed, Rhino_error refusal, Fill fill) -> std::expected<Out, Rhino_error> {
    return require(std::invoke(fill, seed), refusal).transform([&seed] { return std::move(seed); });
}

// --- [ELEMENTS]

template <typename Element>
auto elements_of(Element* _Nullable first [[clang::lifetimebound]], std::size_t count) noexcept -> std::expected<std::span<Element>, Rhino_error> {
    const auto address = std::bit_cast<std::uintptr_t>(first);
    const auto available = std::numeric_limits<std::uintptr_t>::max() - address;
    constexpr auto distance = static_cast<std::uintptr_t>(std::numeric_limits<std::ptrdiff_t>::max());
    return require(count == 0U || (first != nullptr && address % alignof(Element) == 0U), Rhino_error::invalid)
        .and_then([=] { return require(count <= std::min(distance, available) / sizeof(Element), Rhino_error::out_of_range); })
        .transform([=] { return std::views::counted(first, static_cast<std::ptrdiff_t>(count)); });
}

template <std::ranges::input_range Factors, std::integral Count = std::ranges::range_value_t<Factors>>
auto product_of(Factors&& factors, Count seed = 1) -> std::expected<Count, Rhino_error> {
    return std::ranges::fold_left(std::forward<Factors>(factors), std::expected<Count, Rhino_error>{seed}, [](std::expected<Count, Rhino_error> held, Count factor) {
        return held.and_then([factor](Count value) { return filled(Count{}, Rhino_error::out_of_range, [value, factor](Count& product) { return !ckd_mul(&product, value, factor); }); });
    });
}

template <typename Element>
auto ensure_slot(std::vector<Element>& items) -> void {
    const auto capacity = items.capacity();
    const auto expanded = std::min(items.max_size(), std::max<std::size_t>(capacity * 2U, 4U));
    items.reserve(items.size() == capacity ? std::max(capacity + 1U, expanded) : capacity);
}

template <std::ranges::input_range Rows, typename Step, typename Out = std::remove_cvref_t<std::invoke_result_t<Step&, std::ranges::range_reference_t<Rows>>>>
constexpr auto each(Rows&& rows, Step step) -> Out {
    return std::ranges::fold_left(
        std::forward<Rows>(rows), Out{}, [&step](Out held, auto&& row) { return std::move(held).and_then([&] { return std::invoke(step, std::forward<decltype(row)>(row)); }); });
}

template <std::ranges::sized_range Rows, typename Decode, typename Out = std::invoke_result_t<Decode&, std::ranges::range_reference_t<const Rows>>>
constexpr auto traverse(const Rows& rows, Decode decode) -> std::expected<std::vector<typename Out::value_type>, typename Out::error_type> {
    std::vector<typename Out::value_type> values;
    values.reserve(std::ranges::size(rows));
    return each(rows, [&](auto&& row) {
        return std::invoke(decode, std::forward<decltype(row)>(row)).transform([&values](auto&& value) { values.emplace_back(std::forward<decltype(value)>(value)); });
    }).transform([&values] { return std::move(values); });
}

// --- [AGGREGATES]

template <typename... Values>
constexpr auto all(const std::expected<Values, Rhino_error>&... checks) noexcept -> std::expected<void, Rhino_error> {
    return each(std::array<std::expected<void, Rhino_error>, sizeof...(checks)>{(checks ? std::expected<void, Rhino_error>{} : std::unexpected{checks.error()})...}, std::identity{});
}

template <typename Build, typename... Values>
    requires std::invocable<Build&, Values...> && Outcome<std::invoke_result_t<Build&, Values...>>
auto build_from(Build build, std::expected<Values, Rhino_error>... parts) {
    return all(parts...).and_then([&] { return std::invoke(build, *std::move(parts)...); });
}

template <typename Build, typename... Values>
    requires std::invocable<Build&, Values...> && (!Outcome<std::invoke_result_t<Build&, Values...>>)
auto build_from(Build build, std::expected<Values, Rhino_error>... parts) {
    return all(parts...).transform([&] { return std::invoke(build, *std::move(parts)...); });
}

// --- [ENUMERATIONS]

template <typename Enumeration>
    requires std::is_enum_v<Enumeration>
constexpr auto enumerator_of(Enumeration value) noexcept -> std::expected<Enumeration, Rhino_error> {
    return magic_enum::enum_contains(value) ? std::expected<Enumeration, Rhino_error>{value} : std::unexpected{Rhino_error::invalid};
}

template <typename Enumeration, typename Cases>
    requires std::is_enum_v<Enumeration>
constexpr auto visit_enumerator(Enumeration value, Cases cases) {
    return magic_enum::enum_switch(cases, value, std::unexpected{Rhino_error::invalid});
}

// --- [FLAG_SETS]

template <typename Flags>
    requires std::is_enum_v<Flags>
constexpr auto flag_set_of(Flags mask) noexcept -> std::expected<Flags, Rhino_error> {
    return magic_enum::enum_flags_contains(mask) ? std::expected<Flags, Rhino_error>{mask} : std::unexpected{Rhino_error::invalid};
}

template <std::ranges::input_range Rows, typename Flags = decltype(std::ranges::range_value_t<Rows>::encoded)>
    requires std::is_enum_v<Flags> && std::same_as<std::ranges::range_value_t<Rows>, Row<Flags, bool>>
constexpr auto held_flags(Rows&& rows) -> Flags {
    return static_cast<Flags>(std::ranges::fold_left(
        std::forward<Rows>(rows) | std::views::transform([](const Row<Flags, bool>& row) static { return row.decoded ? std::to_underlying(row.encoded) : std::underlying_type_t<Flags>{}; }),
        std::underlying_type_t<Flags>{},
        std::bit_or{}));
}

}

// --- [HANDLES]

constexpr auto operator==(const rhino_handle& left, const rhino_handle& right) noexcept -> bool { return left.index == right.index && left.generation == right.generation && left.pool == right.pool; }
