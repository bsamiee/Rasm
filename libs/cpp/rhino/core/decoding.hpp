#pragma once

#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>
#include <magic_enum/magic_enum_switch.hpp>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <expected>
#include <functional>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/core/status.hpp"

namespace rasm::rhino {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Value>
concept Outcome = requires { typename Value::value_type; } && std::same_as<Value, std::expected<typename Value::value_type, Refusal>>;

template <typename Value, typename... Cases>
concept One_of = (std::same_as<Value, Cases> || ...);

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

    constexpr auto decode(Encoded value) const noexcept -> std::expected<Decoded, Refusal> {
        const auto found = std::ranges::find(rows, value, &Row<Encoded, Decoded>::encoded);
        return found == rows.end() ? std::unexpected{Refusal::invalid} : std::expected<Decoded, Refusal>{found->decoded};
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
constexpr auto present(Value* _Nullable found [[clang::lifetimebound]], Refusal refusal) noexcept -> std::expected<std::reference_wrapper<Value>, Refusal> {
    return found == nullptr ? std::unexpected{refusal} : std::expected<std::reference_wrapper<Value>, Refusal>{*found};
}

template <typename Value>
constexpr auto borrowed(Value* _Nullable found [[clang::lifetimebound]]) noexcept -> std::optional<Value&> {
    return found == nullptr ? std::nullopt : std::optional<Value&>{*found};
}

template <typename Given, std::invocable<Given&> Decode, typename Decoded = std::invoke_result_t<Decode&, Given&>, typename Value = Decoded::value_type>
auto decode_optional(std::optional<Given&> given, Decode decode) -> std::expected<std::optional<Value>, typename Decoded::error_type> {
    return given ? std::invoke(decode, *given).transform([](Value decoded) { return std::optional<Value>{std::move(decoded)}; }) : std::expected<std::optional<Value>, typename Decoded::error_type>{};
}

constexpr auto require(bool holds, Refusal refusal) noexcept -> std::expected<void, Refusal> { return holds ? std::expected<void, Refusal>{} : std::unexpected{refusal}; }

// --- [ELEMENTS]

template <typename Element>
auto elements_of(Element* _Nullable first [[clang::lifetimebound]], std::size_t count) noexcept -> std::expected<std::span<Element>, Refusal> {
    constexpr auto maximum = static_cast<std::size_t>(std::numeric_limits<std::ptrdiff_t>::max()) / sizeof(Element);
    return require(count == 0 || first != nullptr, Refusal::invalid).and_then([count] { return require(count <= maximum, Refusal::out_of_range); }).transform([first, count] {
        return std::views::counted(first, static_cast<std::ptrdiff_t>(count));
    });
}

template <typename Element>
auto ensure_slot(std::vector<Element>& items) -> void {
    const auto capacity = items.capacity();
    const auto expanded = std::min(items.max_size(), std::max<std::size_t>(capacity * 2U, 4U));
    items.reserve(items.size() == capacity ? std::max(capacity + 1U, expanded) : capacity);
}

template <std::ranges::input_range Elements,
    std::invocable<std::ranges::range_reference_t<Elements>> Action,
    typename Result = std::remove_cvref_t<std::invoke_result_t<Action&, std::ranges::range_reference_t<Elements>>>>
constexpr auto try_for_each(Elements&& elements, Action action) -> Result {
    auto refused = std::forward<Elements>(elements) | std::views::transform([&action](auto&& element) {
        return std::views::single(std::invoke(action, std::forward<decltype(element)>(element))) | std::views::filter(std::not_fn(&Result::has_value));
    }) | std::views::join;
    const auto first = refused.begin();
    return first == refused.end() ? Result{} : *first;
}

template <std::ranges::sized_range Elements,
    std::invocable<std::ranges::range_reference_t<const Elements>> Decode,
    typename Decoded = std::invoke_result_t<Decode&, std::ranges::range_reference_t<const Elements>>>
auto decode_each(const Elements& elements, Decode decode) -> std::expected<std::vector<typename Decoded::value_type>, typename Decoded::error_type> {
    std::vector<typename Decoded::value_type> values;
    values.reserve(static_cast<std::size_t>(std::ranges::size(elements)));
    return try_for_each(elements, [&](auto&& element) {
        return std::invoke(decode, std::forward<decltype(element)>(element)).transform([&values](Decoded::value_type value) { values.push_back(std::move(value)); });
    }).transform([&values] { return std::move(values); });
}

// --- [AGGREGATES]

template <typename... Values>
constexpr auto all(const std::expected<Values, Refusal>&... checks) noexcept -> std::expected<void, Refusal> {
    const std::array<std::expected<void, Refusal>, sizeof...(checks)> results{(checks ? std::expected<void, Refusal>{} : std::unexpected{checks.error()})...};
    const auto first = std::ranges::find_if_not(results, &std::expected<void, Refusal>::has_value);
    return first == results.end() ? std::expected<void, Refusal>{} : *first;
}

template <typename Build, typename... Values>
    requires std::invocable<Build&, Values...> && Outcome<std::invoke_result_t<Build&, Values...>>
auto build_from(Build build, std::expected<Values, Refusal>... parts) {
    return all(parts...).and_then([&] { return std::invoke(build, *std::move(parts)...); });
}

template <typename Build, typename... Values>
    requires std::invocable<Build&, Values...> && (!Outcome<std::invoke_result_t<Build&, Values...>>)
auto build_from(Build build, std::expected<Values, Refusal>... parts) {
    return all(parts...).transform([&] { return std::invoke(build, *std::move(parts)...); });
}

// --- [ENUMERATIONS]

template <typename Enumeration>
    requires std::is_enum_v<Enumeration>
constexpr auto enumerator_of(Enumeration value) noexcept -> std::expected<Enumeration, Refusal> {
    return magic_enum::enum_contains(value) ? std::expected<Enumeration, Refusal>{value} : std::unexpected{Refusal::invalid};
}

template <typename Enumeration, typename Cases>
    requires std::is_enum_v<Enumeration>
constexpr auto visit_enumerator(Enumeration value, Cases cases) {
    return [&]<std::size_t... Index, typename Result = std::common_type_t<std::invoke_result_t<Cases&, magic_enum::enum_constant<magic_enum::enum_value<Enumeration, Index>()>>...>>(
               std::index_sequence<Index...>) -> Result {
        return magic_enum::enum_switch(cases, value, Result{std::unexpect, Refusal::invalid});
    }(std::make_index_sequence<magic_enum::enum_count<Enumeration>()>{});
}

// --- [FLAG_SETS]

template <typename Flags>
    requires std::is_enum_v<Flags>
constexpr auto flag_set_of(Flags mask) noexcept -> std::expected<Flags, Refusal> {
    return magic_enum::enum_flags_contains(mask) ? std::expected<Flags, Refusal>{mask} : std::unexpected{Refusal::invalid};
}

}
