#pragma once

#include <cstddef>
#include <iterator>
#include <optional>
#include <span>
#include <string_view>

namespace data::outcomes {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
constexpr auto borrowed(Value* _Nullable found [[clang::lifetimebound]]) noexcept -> std::optional<Value&> {
    return found == nullptr ? std::nullopt : std::optional<Value&>{*found};
}

constexpr auto text_of(const char* _Nullable value [[clang::lifetimebound]]) noexcept -> std::string_view {
    return borrowed(value).transform([](const char& first [[clang::lifetimebound]]) static { return std::string_view{&first}; }).value_or(std::string_view{""});
}

template <std::input_iterator Place, std::sentinel_for<Place> Last>
constexpr auto borrowed(Place found [[clang::lifetimebound]], Last last) -> std::optional<std::iter_reference_t<Place>> {
    return found == last ? std::nullopt : std::optional<std::iter_reference_t<Place>>{*found};
}

template <typename Item>
constexpr auto borrowed(Item* _Nullable first [[clang::lifetimebound]], std::size_t count) noexcept -> std::span<Item> {
#pragma clang unsafe_buffer_usage begin
    return {first, first != nullptr ? count : 0UZ};
#pragma clang unsafe_buffer_usage end
}

constexpr auto borrowed(const auto& rows [[clang::lifetimebound]]) noexcept -> decltype(borrowed(rows.first, std::size_t{rows.count})) { return borrowed(rows.first, rows.count); }

template <typename Item, std::size_t Extent>
constexpr auto at(std::span<Item, Extent> rows, std::size_t index) noexcept -> std::optional<Item&> {
    return index < rows.size() ? std::optional<Item&>{rows[index]} : std::nullopt;
}

}
