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
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <variant>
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

// --- [MODELS] --------------------------------------------------------------------------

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

template <typename Element>
class Borrowed_span {
public:
    constexpr explicit Borrowed_span(std::span<const Element> borrowed) noexcept
        : held_{borrowed} {}

    constexpr explicit Borrowed_span(std::vector<Element> owned) noexcept
        : held_{std::move(owned)} {}

    constexpr auto span() const noexcept -> std::span<const Element> {
        return held_.visit(Overloaded{[](std::span<const Element> view) static noexcept { return view; },
            [](const std::vector<Element>& owned) static noexcept -> std::span<const Element> { return owned; }});
    }

private:
    std::variant<std::span<const Element>, std::vector<Element>> held_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [HOST_ANSWERS]

template <typename Value>
constexpr auto present(Value* _Nullable found [[clang::lifetimebound]], Rhino_error refusal) noexcept -> std::expected<std::reference_wrapper<Value>, Rhino_error> {
    return found == nullptr ? std::unexpected{refusal} : std::expected<std::reference_wrapper<Value>, Rhino_error>{*found};
}

template <typename Value>
    requires(!std::is_reference_v<Value>)
constexpr auto present(std::optional<Value> found, Rhino_error refusal) noexcept(std::is_nothrow_move_constructible_v<Value>) -> std::expected<Value, Rhino_error> {
    return found ? std::expected<Value, Rhino_error>{std::move(*found)} : std::unexpected{refusal};
}

template <typename Value>
constexpr auto present(std::optional<Value&> found, Rhino_error refusal) noexcept -> std::expected<std::reference_wrapper<Value>, Rhino_error> {
    return found ? std::expected<std::reference_wrapper<Value>, Rhino_error>{*found} : std::unexpected{refusal};
}

template <typename Value>
constexpr auto borrowed(Value* _Nullable found [[clang::lifetimebound]]) noexcept -> std::optional<Value&> {
    return found == nullptr ? std::nullopt : std::optional<Value&>{*found};
}

template <typename Given, std::invocable<Given&> Decode, typename Decoded = std::invoke_result_t<Decode&, Given&>, typename Value = Decoded::value_type>
constexpr auto decode_optional(std::optional<Given&> given, Decode decode) -> std::expected<std::optional<Value>, typename Decoded::error_type> {
    return given ? std::invoke(decode, *given).transform([](Value decoded) { return std::optional<Value>{std::move(decoded)}; }) : std::expected<std::optional<Value>, typename Decoded::error_type>{};
}

constexpr auto require(bool holds, Rhino_error refusal) noexcept -> std::expected<void, Rhino_error> { return holds ? std::expected<void, Rhino_error>{} : std::unexpected{refusal}; }

template <std::move_constructible Out, std::invocable<Out&> Fill>
    requires std::convertible_to<std::invoke_result_t<Fill&, Out&>, bool>
constexpr auto filled(Out seed, Rhino_error refusal, Fill fill) -> std::expected<Out, Rhino_error> {
    return require(std::invoke(fill, seed), refusal).transform([&seed] { return std::move(seed); });
}

// --- [ELEMENTS]

template <std::integral Count>
constexpr auto bounded_count(std::size_t count) noexcept -> std::expected<Count, Rhino_error> {
    return std::in_range<Count>(count) ? std::expected<Count, Rhino_error>{static_cast<Count>(count)} : std::unexpected{Rhino_error::out_of_range};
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
constexpr auto product_of(Factors&& factors, Count seed = 1) -> std::expected<Count, Rhino_error> {
    return std::ranges::fold_left(std::forward<Factors>(factors), std::expected<Count, Rhino_error>{seed}, [](std::expected<Count, Rhino_error> held, Count factor) {
        return held.and_then([factor](Count value) { return filled(Count{}, Rhino_error::out_of_range, [value, factor](Count& product) { return !ckd_mul(&product, value, factor); }); });
    });
}

constexpr auto strided_bounds(std::size_t rows, std::size_t width, std::size_t element_size, std::size_t stride, std::size_t buffer_length) noexcept -> std::expected<Strided_bounds, Rhino_error> {
    return require(element_size != 0U && stride / element_size >= width, Rhino_error::invalid)
        .and_then([=] { return product_of(std::array{rows, stride}); })
        .and_then([=](std::size_t total) {
            return require(total <= buffer_length, Rhino_error::out_of_range)
                .transform([=] { return Strided_bounds{.rows = rows, .row_bytes = width * element_size, .stride = stride, .total_bytes = total}; });
        });
}

inline auto disjoint(std::span<const std::byte> left, std::span<const std::byte> right) noexcept -> bool {
    const auto left_start = std::bit_cast<std::uintptr_t>(left.data());
    const auto right_start = std::bit_cast<std::uintptr_t>(right.data());
    return left.empty() || right.empty() || (left_start < right_start ? right_start - left_start >= left.size() : left_start - right_start >= right.size());
}

template <typename Left, typename Right>
auto disjoint(std::span<Left> left, std::span<Right> right) noexcept -> bool {
    return disjoint(std::as_bytes(left), std::as_bytes(right));
}

template <typename Element, typename Target>
auto scoped_read(std::span<const Element> source, std::span<Target> target) -> Borrowed_span<Element> {
    return disjoint(source, target) ? Borrowed_span<Element>{source} : Borrowed_span<Element>{std::vector<Element>{std::from_range, source}};
}

template <typename Element>
auto ensure_slot(std::vector<Element>& items) -> void {
    const auto capacity = items.capacity();
    const auto expanded = std::min(items.max_size(), std::max<std::size_t>(std::saturating_mul(capacity, 2UZ), 4UZ));
    items.reserve(items.size() == capacity ? std::max(std::saturating_add(capacity, 1UZ), expanded) : capacity);
}

template <std::ranges::input_range Rows, typename Step, typename Out = std::remove_cvref_t<std::invoke_result_t<Step&, std::ranges::range_reference_t<Rows>>>>
constexpr auto each(Rows&& rows, Step step) -> Out {
    auto refusals = std::forward<Rows>(rows)
                    | std::views::transform([&step](auto&& row) -> std::optional<typename Out::error_type> {
                          auto result = std::invoke(step, std::forward<decltype(row)>(row));
                          return result ? std::nullopt : std::optional<typename Out::error_type>{std::move(result).error()};
                      })
                    | std::views::join;
    const auto first = refusals.begin();
    return first == refusals.end() ? Out{} : std::unexpected{std::move(*first)};
}

template <std::ranges::input_range Rows, typename Decode, typename Out = std::invoke_result_t<Decode&, std::ranges::range_reference_t<Rows>>>
constexpr auto traverse(Rows&& rows, Decode decode) -> std::expected<std::vector<typename Out::value_type>, typename Out::error_type> {
    std::vector<typename Out::value_type> values;
    constexpr Overloaded reserve{
        [](auto& target, std::ranges::sized_range auto& source) static { target.reserve(std::ranges::size(source)); },
        [](auto&, std::ranges::range auto&) static noexcept {}
    };
    reserve(values, rows);
    return each(std::forward<Rows>(rows), [&](auto&& row) {
        return std::invoke(decode, std::forward<decltype(row)>(row)).transform([&values](auto&& value) { values.emplace_back(std::forward<decltype(value)>(value)); });
    }).transform([&values] { return std::move(values); });
}

// --- [AGGREGATES]

template <typename... Values>
constexpr auto all(const std::expected<Values, Rhino_error>&... checks) noexcept -> std::expected<void, Rhino_error> {
    const std::array<std::expected<void, Rhino_error>, sizeof...(checks)> outcomes{(checks ? std::expected<void, Rhino_error>{} : std::unexpected{checks.error()})...};
    const auto refused = std::ranges::find_if(outcomes, [](const std::expected<void, Rhino_error>& held) static noexcept { return !held.has_value(); });
    return refused == outcomes.end() ? std::expected<void, Rhino_error>{} : *refused;
}

template <typename Build, typename... Values>
    requires std::invocable<Build&, Values...> && Outcome<std::invoke_result_t<Build&, Values...>>
constexpr auto build_from(Build build, std::expected<Values, Rhino_error>... parts) {
    return all(parts...).and_then([&] { return std::invoke(build, *std::move(parts)...); });
}

template <typename Build, typename... Values>
    requires std::invocable<Build&, Values...> && (!Outcome<std::invoke_result_t<Build&, Values...>>)
constexpr auto build_from(Build build, std::expected<Values, Rhino_error>... parts) {
    return all(parts...).transform([&] { return std::invoke(build, *std::move(parts)...); });
}

}
