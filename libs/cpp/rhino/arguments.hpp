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
#include "data/outcomes/requirements.hpp"
#include "data/outcomes/traversal.hpp"
#include "errors.hpp"

namespace rhino::values {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Interface, typename Sdk>
concept Same_layout = sizeof(Interface) == sizeof(Sdk) && alignof(Interface) == alignof(Sdk) && std::is_trivially_copyable_v<Interface>;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REPORTS]

template <typename Report>
    requires std::is_trivially_copyable_v<Report>
auto cleared(Report* _Nullable slot [[clang::lifetimebound]], std::type_identity_t<Report> blank = {}) noexcept -> std::optional<Report&> {
    const auto held = data::outcomes::borrowed(slot);
    std::ranges::for_each(held, [&blank](Report& report) noexcept { report = blank; });
    return held;
}

inline auto naming(std::int32_t& refused [[clang::lifetimebound]]) noexcept {
    return [&refused](Rhino_error cause, std::size_t at) noexcept {
        refused = static_cast<std::int32_t>(at);
        return cause;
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
    return data::outcomes::require(count == 0U || (first != nullptr && address % alignof(Element) == 0U), Rhino_error::invalid)
        .and_then([=] { return data::outcomes::require(count <= std::min(distance, available) / sizeof(Element), Rhino_error::out_of_range); })
        .transform([=] { return count == 0U ? std::span<Element>{} : std::views::counted(first, static_cast<std::ptrdiff_t>(count)); });
}

inline auto bytes_of(const void* _Nullable first [[clang::lifetimebound]], std::size_t length) noexcept -> std::expected<std::span<const std::byte>, Rhino_error> {
    return elements_of(static_cast<const std::byte*>(first), length);
}

template <std::ranges::input_range Factors, std::integral Count = std::ranges::range_value_t<Factors>>
    requires std::integral<std::ranges::range_value_t<Factors>>
constexpr auto product_of(Factors&& factors, Count seed = 1) -> std::expected<Count, Rhino_error> {
    return data::outcomes::fold(std::forward<Factors>(factors), seed, [](Count held, std::ranges::range_value_t<Factors> factor) static {
        return data::outcomes::filled(Count{}, Rhino_error::out_of_range, [held, factor](Count& product) { return !ckd_mul(&product, held, factor); });
    });
}

template <typename Left, std::size_t LeftSize, typename Right, std::size_t RightSize>
auto disjoint(std::span<Left, LeftSize> left, std::span<Right, RightSize> right) noexcept -> bool {
    const auto left_start = std::bit_cast<std::uintptr_t>(left.data());
    const auto right_start = std::bit_cast<std::uintptr_t>(right.data());
    return left.empty() || right.empty() || (left_start < right_start ? right_start - left_start >= left.size_bytes() : left_start - right_start >= right.size_bytes());
}

}
