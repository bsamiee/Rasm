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

// --- [OPERATIONS] ----------------------------------------------------------------------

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

template <typename Element, std::invocable<const Element&> Decode>
auto decode_each(std::span<const Element> elements, Decode decode) {
    using Value = std::invoke_result_t<Decode&, const Element&>::value_type;
    std::vector<Value> values;
    values.reserve(elements.size());
    return std::ranges::fold_left(elements, std::expected<std::vector<Value>, Refusal>{std::move(values)}, [&decode](std::expected<std::vector<Value>, Refusal> decoded, const Element& element) {
        return std::move(decoded).and_then([&decode, &element](std::vector<Value> held) {
            return std::invoke(decode, element).transform([&held](Value value) {
                held.push_back(std::move(value));
                return std::move(held);
            });
        });
    });
}

// --- [AGGREGATES]

template <typename Build, typename... Values>
    requires std::invocable<Build&, Values...>
auto build_from(Build build, std::expected<Values, Refusal>... parts) -> std::expected<std::invoke_result_t<Build&, Values...>, Refusal> {
    const std::array<std::optional<Refusal>, sizeof...(Values)> refusals{(parts ? std::optional<Refusal>{} : std::optional{parts.error()})...};
    const auto refused = std::ranges::find_if(refusals, [](const std::optional<Refusal>& refusal) { return refusal.has_value(); });
    return refused == refusals.end() ? std::expected<std::invoke_result_t<Build&, Values...>, Refusal>{std::invoke(build, *std::move(parts)...)} : std::unexpected{**refused};
}

// --- [ENUMERATIONS]

template <auto First, auto... Rest>
    requires Enumerators<First, Rest...>
constexpr auto enumerator_of(decltype(First) value) noexcept -> std::expected<decltype(First), Refusal> {
    return ((value == First) || ... || (value == Rest)) ? std::expected<decltype(First), Refusal>{value} : std::unexpected{Refusal::Invalid};
}

template <auto False, auto True>
    requires Enumerators<False, True>
constexpr auto boolean_of(decltype(False) value) noexcept -> std::expected<bool, Refusal> {
    return enumerator_of<False, True>(value).transform([](decltype(False) decoded) noexcept { return decoded == True; });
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
    return !std::isfinite(value) ? std::unexpected{Refusal::Invalid} : value <= 0.0 ? std::unexpected{Refusal::Outside} : std::expected<double, Refusal>{value};
}

}
