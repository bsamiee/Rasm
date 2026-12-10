#pragma once

#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <expected>
#include <functional>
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

template <typename Value>
using Outcome_of = std::conditional_t<Outcome<Value>, Value, std::expected<Value, Refusal>>;

// --- [MODELS] --------------------------------------------------------------------------

template <typename... Cases>
struct Overloaded : Cases..., std::ranges::range_adaptor_closure<Overloaded<Cases...>> {
    constexpr explicit Overloaded(Cases... cases) noexcept((std::is_nothrow_move_constructible_v<Cases> && ...))
        : Cases{std::move(cases)}... {}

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
auto elements_of(const Element* _Nullable first [[clang::lifetimebound]], std::size_t count) noexcept -> std::expected<std::span<const Element>, Refusal> {
    if (count != 0 && first == nullptr) {
        return std::unexpected{Refusal::invalid};
    }
#pragma clang unsafe_buffer_usage begin
    return std::span<const Element>{first, count};
#pragma clang unsafe_buffer_usage end
}

template <typename Element>
auto ensure_slot(std::vector<Element>& items) -> void {
    if (items.size() == items.capacity()) {
        items.reserve(std::max<std::size_t>(items.capacity() * 2U, 4U));
    }
}

template <std::ranges::sized_range Elements,
          std::invocable<std::ranges::range_reference_t<const Elements>> Decode,
          typename Decoded = std::invoke_result_t<Decode&, std::ranges::range_reference_t<const Elements>>>
auto decode_each(const Elements& elements, Decode decode) -> std::expected<std::vector<typename Decoded::value_type>, typename Decoded::error_type> {
    using Element = Decoded::value_type;
    using Result = std::expected<std::vector<Element>, typename Decoded::error_type>;
    std::vector<Element> values;
    values.reserve(static_cast<std::size_t>(std::ranges::size(elements)));
    return std::ranges::fold_left(elements, Result{std::move(values)}, [&decode](Result held, auto&& element) {
        return std::move(held).and_then([&decode, &element](std::vector<Element> collected) {
            return std::invoke(decode, element).transform([&collected](Element value) {
                collected.push_back(std::move(value));
                return std::move(collected);
            });
        });
    });
}

// --- [AGGREGATES]

template <typename... Values>
constexpr auto all(const std::expected<Values, Refusal>&... checks) noexcept -> std::expected<void, Refusal> {
    std::expected<void, Refusal> result{};
    const bool _ = ((checks ? true : (result = std::unexpected{checks.error()}, false)) && ...);
    return result;
}

template <typename Build, typename... Values, typename Built = Outcome_of<std::invoke_result_t<Build&, Values...>>>
    requires std::invocable<Build&, Values...>
auto build_from(Build build, std::expected<Values, Refusal>... parts) -> Built {
    return all(parts...).and_then([&] -> Built {
        if constexpr (std::is_void_v<std::invoke_result_t<Build&, Values...>>) {
            std::invoke(build, *std::move(parts)...);
            return {};
        } else {
            return Built{std::invoke(build, *std::move(parts)...)};
        }
    });
}

// --- [ENUMERATIONS]

template <typename Enumeration>
    requires std::is_enum_v<Enumeration>
constexpr auto enumerator_of(Enumeration value) noexcept -> std::expected<Enumeration, Refusal> {
    return magic_enum::enum_contains(value) ? std::expected<Enumeration, Refusal>{value} : std::unexpected{Refusal::invalid};
}

// --- [FLAG_SETS]

template <typename Flags>
    requires std::is_enum_v<Flags>
constexpr auto flag_set_of(Flags mask) noexcept -> std::expected<Flags, Refusal> {
    return magic_enum::enum_flags_contains(mask) ? std::expected<Flags, Refusal>{mask} : std::unexpected{Refusal::invalid};
}

}
