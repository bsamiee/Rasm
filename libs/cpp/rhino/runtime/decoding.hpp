#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <expected>
#include <functional>
#include <optional>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/runtime/status.hpp"

namespace rasm::rhino {

// --- [TYPES] ---------------------------------------------------------------------------

template <auto First, auto... Rest>
concept Enumerators = std::is_enum_v<decltype(First)> && (std::same_as<decltype(First), decltype(Rest)> && ...);

template <typename Value>
concept Outcome = requires { typename Value::value_type; } && std::same_as<Value, std::expected<typename Value::value_type, Refusal>>;

template <typename Value>
using OutcomeOf = std::conditional_t<Outcome<Value>, Value, std::expected<Value, Refusal>>;

// --- [MODELS] --------------------------------------------------------------------------

template <typename... Cases>
struct Overloaded : Cases... {
    using Cases::operator()...;
};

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
        return found == rows.end() ? std::unexpected{Refusal::Invalid} : std::expected<Decoded, Refusal>{found->decoded};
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
constexpr auto present(Value* _Nullable found, Refusal refusal) noexcept -> std::expected<std::reference_wrapper<Value>, Refusal> {
    return found == nullptr ? std::unexpected{refusal} : std::expected<std::reference_wrapper<Value>, Refusal>{*found};
}

constexpr auto require(bool holds, Refusal refusal) noexcept -> std::expected<void, Refusal> { return holds ? std::expected<void, Refusal>{} : std::unexpected{refusal}; }

// --- [ELEMENTS]

template <typename Element>
auto elements_of(const Element* _Nullable first, std::size_t count) noexcept -> std::expected<std::span<const Element>, Refusal> {
    if (count != 0 && first == nullptr) {
        return std::unexpected{Refusal::Invalid};
    }
#pragma clang unsafe_buffer_usage begin
    return std::span<const Element>{first, count};
#pragma clang unsafe_buffer_usage end
}

template <typename Element, std::invocable<const Element&> Decode, typename Value = std::invoke_result_t<Decode&, const Element&>::value_type>
auto decode_each(std::span<const Element> elements, Decode decode) -> std::expected<std::vector<Value>, Refusal> {
    std::vector<Value> values;
    values.reserve(elements.size());
    for (const Element& element : elements) {
        std::expected<Value, Refusal> decoded = std::invoke(decode, element);
        if (!decoded) {
            return std::unexpected{decoded.error()};
        }
        values.push_back(*std::move(decoded));
    }
    return values;
}

// --- [AGGREGATES]

template <typename Build, typename... Values, typename Built = OutcomeOf<std::invoke_result_t<Build&, Values...>>>
    requires std::invocable<Build&, Values...>
auto build_from(Build build, std::expected<Values, Refusal>... parts) -> Built {
    const std::array<std::optional<Refusal>, sizeof...(Values)> refusals{(parts ? std::optional<Refusal>{} : std::optional{parts.error()})...};
    const auto refused = std::ranges::find_if(refusals, [](const std::optional<Refusal>& refusal) { return refusal.has_value(); });
    return refused == refusals.end() ? Built{std::invoke(build, *std::move(parts)...)} : std::unexpected{**refused};
}

// --- [ENUMERATIONS]

template <auto First, auto... Rest>
    requires Enumerators<First, Rest...>
constexpr auto enumerator_of(decltype(First) value) noexcept -> std::expected<decltype(First), Refusal> {
    return ((value == First) || ... || (value == Rest)) ? std::expected<decltype(First), Refusal>{value} : std::unexpected{Refusal::Invalid};
}

// --- [FLAG_SETS]

template <auto First, auto... Rest>
    requires Enumerators<First, Rest...>
constexpr auto flag_set_of(std::underlying_type_t<decltype(First)> mask) noexcept -> std::expected<std::underlying_type_t<decltype(First)>, Refusal> {
    return (mask & ~(std::to_underlying(First) | ... | std::to_underlying(Rest))) == 0U ? std::expected<std::underlying_type_t<decltype(First)>, Refusal>{mask} : std::unexpected{Refusal::Invalid};
}

template <typename Flags>
    requires std::is_enum_v<Flags>
constexpr auto has_flag(std::type_identity_t<std::underlying_type_t<Flags>> mask, Flags flag) noexcept -> bool {
    return (mask & std::to_underlying(flag)) != std::underlying_type_t<Flags>{};
}

template <typename Flags>
    requires std::is_enum_v<Flags>
constexpr auto flag_of(bool set, Flags flag) noexcept -> std::underlying_type_t<Flags> {
    return set ? std::to_underlying(flag) : std::underlying_type_t<Flags>{};
}

// --- [SCALARS]

inline auto positive(double value) noexcept -> std::expected<double, Refusal> {
    return !std::isfinite(value) ? std::unexpected{Refusal::Invalid} : value <= 0.0 ? std::unexpected{Refusal::OutOfRange} : std::expected<double, Refusal>{value};
}

}
