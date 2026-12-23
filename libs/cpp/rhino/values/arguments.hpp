#pragma once

#include <stdckdint.h>

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/values/errors.hpp"

namespace rhino::values {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Value>
concept Outcome = requires { typename Value::value_type; } && std::same_as<Value, std::expected<typename Value::value_type, Rhino_error>>;

template <typename Value, typename... Cases>
concept One_of = (std::same_as<std::remove_cvref_t<Value>, Cases> || ...);

template <typename Interface, typename Sdk>
concept Same_layout = sizeof(Interface) == sizeof(Sdk) && alignof(Interface) == alignof(Sdk) && std::is_trivially_copyable_v<Interface>;

template <typename... Cases>
struct Overloaded : Cases..., std::ranges::range_adaptor_closure<Overloaded<Cases...>> {
    using Cases::operator()...;
};

template <typename... Cases>
Overloaded(Cases...) -> Overloaded<Cases...>;

struct Strided_bounds {
    std::size_t rows;
    std::size_t row_bytes;
    std::size_t stride;
    std::size_t total_bytes;
};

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

template <typename Value>
constexpr auto borrowed(Value* _Nullable found [[clang::lifetimebound]]) noexcept -> std::optional<Value&> {
    return found == nullptr ? std::nullopt : std::optional<Value&>{*found};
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

inline auto writable_bytes_of(void* _Nullable first [[clang::lifetimebound]], std::size_t length) noexcept -> std::expected<std::span<std::byte>, Rhino_error> {
    return elements_of(static_cast<std::byte*>(first), length);
}

template <std::ranges::input_range Factors, std::integral Count = std::ranges::range_value_t<Factors>>
    requires std::integral<std::ranges::range_value_t<Factors>>
constexpr auto product_of(Factors&& factors, Count seed = 1) -> std::expected<Count, Rhino_error> {
    const auto multiply = [](std::expected<Count, Rhino_error> held, std::ranges::range_value_t<Factors> factor) static {
        return held.and_then([factor](Count value) { return filled(Count{}, Rhino_error::out_of_range, [value, factor](Count& product) { return !ckd_mul(&product, value, factor); }); });
    };
    return std::ranges::fold_left(std::forward<Factors>(factors), std::expected<Count, Rhino_error>{seed}, multiply);
}

constexpr auto strided_bounds(std::size_t rows, std::size_t width, std::size_t element_size, std::size_t row_stride, std::size_t buffer_length) noexcept -> std::expected<Strided_bounds, Rhino_error> {
    const auto limit = row_stride == 0UZ ? std::numeric_limits<std::size_t>::max() : row_stride;
    return require(element_size != 0UZ && width <= limit / element_size, Rhino_error::invalid).and_then([=] {
        const auto row_bytes = width * element_size;
        const auto stride = row_stride == 0UZ ? row_bytes : row_stride;
        const bool empty = rows == 0UZ || row_bytes == 0UZ;
        return require(empty || (row_bytes <= buffer_length && rows - 1UZ <= (buffer_length - row_bytes) / stride), Rhino_error::out_of_range).transform([=] {
            return Strided_bounds{.rows = rows, .row_bytes = row_bytes, .stride = stride, .total_bytes = empty ? 0UZ : (rows - 1UZ) * stride + row_bytes};
        });
    });
}

template <typename Left, std::size_t LeftSize, typename Right, std::size_t RightSize>
auto disjoint(std::span<Left, LeftSize> left, std::span<Right, RightSize> right) noexcept -> bool {
    const auto left_start = std::bit_cast<std::uintptr_t>(left.data());
    const auto right_start = std::bit_cast<std::uintptr_t>(right.data());
    return left.empty() || right.empty() || (left_start < right_start ? right_start - left_start >= left.size_bytes() : left_start - right_start >= right.size_bytes());
}

template <typename Element, typename Allocator>
auto ensure_slot(std::vector<Element, Allocator>& items) -> void {
    const auto needed = items.size() + 1UZ;
    items.reserve(needed <= items.capacity() ? needed : std::max(needed, std::min(items.max_size(), std::saturating_mul(items.capacity(), 2UZ))));
}

// --- [ITERATION]

template <std::ranges::input_range Rows, typename Step, typename Out = std::remove_cvref_t<std::invoke_result_t<Step&, std::ranges::range_reference_t<Rows>>>>
constexpr auto each(Rows&& rows, Step step) -> Out {
    auto&& source = std::forward<Rows>(rows);
    auto row = std::ranges::begin(source);
    const auto last = std::ranges::end(source);
    Out outcome{};
    while (outcome && row != last) {
        outcome = std::invoke(step, *row).and_then([&row](auto&&...) {
            std::ranges::advance(row, 1);
            return Out{};
        });
    }
    return outcome;
}

template <typename Held, std::invocable<Held&> Next>
constexpr auto exhaust(std::optional<Held> pending, Next next) -> void {
    while (pending) {
        pending = std::invoke(next, *pending);
    }
}

template <std::ranges::input_range Rows, typename Decode, typename Out = std::invoke_result_t<Decode&, std::ranges::range_reference_t<Rows>>>
constexpr auto traverse(Rows&& rows, Decode decode) -> std::expected<std::vector<typename Out::value_type>, typename Out::error_type> {
    std::vector<typename Out::value_type> values;
    values.reserve(Overloaded{[](std::ranges::sized_range auto& sized) static { return static_cast<std::size_t>(std::ranges::size(sized)); }, [](auto&) static { return 0UZ; }}(rows));
    return each(std::forward<Rows>(rows), [&](auto&& row) {
        return std::invoke(decode, std::forward<decltype(row)>(row)).transform([&values](auto&& value) { values.emplace_back(std::forward<decltype(value)>(value)); });
    }).transform([&values] { return std::move(values); });
}

// --- [AGGREGATES]

constexpr auto all() noexcept -> std::expected<void, Rhino_error> { return {}; }

template <typename Value, typename... Values>
constexpr auto all(const std::expected<Value, Rhino_error>& first, const std::expected<Values, Rhino_error>&... rest) noexcept -> std::expected<void, Rhino_error> {
    return first ? all(rest...) : std::unexpected{first.error()};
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
