#pragma once

#include <cstddef>
#include <optional>
#include <span>

namespace data::outcomes {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
constexpr auto borrowed(Value* _Nullable found [[clang::lifetimebound]]) noexcept -> std::optional<Value&> {
    return found == nullptr ? std::nullopt : std::optional<Value&>{*found};
}

template <typename Item>
constexpr auto borrowed(Item* _Nullable first [[clang::lifetimebound]], std::size_t count) noexcept -> std::span<Item> {
#pragma clang unsafe_buffer_usage begin
    return {first, first != nullptr ? count : 0UZ};
#pragma clang unsafe_buffer_usage end
}

}
