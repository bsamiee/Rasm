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

#include "rhino/runtime/handles.hpp"

namespace rasm::rhino {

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

template <typename Build, typename... Values>
    requires std::invocable<Build&, Values...>
auto build_from(Build build, std::expected<Values, Refusal>... parts) -> std::expected<std::invoke_result_t<Build&, Values...>, Refusal> {
    const std::array<std::optional<Refusal>, sizeof...(Values)> refusals{(parts ? std::optional<Refusal>{} : std::optional{parts.error()})...};
    const auto refused = std::ranges::find_if(refusals, [](const std::optional<Refusal>& refusal) { return refusal.has_value(); });
    return refused == refusals.end() ? std::expected<std::invoke_result_t<Build&, Values...>, Refusal>{std::invoke(build, *std::move(parts)...)} : std::unexpected{**refused};
}

// --- [ENUMERATIONS]

template <auto False, auto True>
    requires std::is_enum_v<decltype(False)> && std::same_as<decltype(False), decltype(True)>
constexpr auto boolean_of(decltype(False) value) noexcept -> std::expected<bool, Refusal> {
    return value == False ? std::expected<bool, Refusal>{false} : value == True ? std::expected<bool, Refusal>{true} : std::unexpected{Refusal::Invalid};
}

template <auto... Flags>
    requires(sizeof...(Flags) != 0 && std::is_enum_v<decltype(Flags...[0])> && (std::same_as<decltype(Flags), decltype(Flags...[0])> && ...))
constexpr auto flag_set_of(std::underlying_type_t<decltype(Flags...[0])> mask) noexcept -> std::expected<std::underlying_type_t<decltype(Flags...[0])>, Refusal> {
    return (mask & ~(std::to_underlying(Flags) | ...)) == 0U ? std::expected<std::underlying_type_t<decltype(Flags...[0])>, Refusal>{mask} : std::unexpected{Refusal::Invalid};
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
