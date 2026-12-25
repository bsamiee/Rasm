#pragma once

#import <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#include "graphics/shading/medium.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Lane : std::uint8_t { other, real, whole };

struct Layout {
    struct Field {
        std::size_t offset;
        const Layout* content;
    };

    std::size_t size;
    Lane lane{};
    std::span<const Field> fields{};
};

struct Inlined {
    std::vector<std::byte> bytes;
    const Layout* _Nullable layout;

    explicit(false) Inlined(std::vector<std::byte> held, const Layout* _Nullable stated = nullptr)
        : bytes{std::move(held)}, layout{stated} {}

    auto operator==(const Inlined&) const -> bool = default;
};

// --- [VALUES] --------------------------------------------------------------------------

template <typename Value>
inline constexpr bool overlaid = false;

template <>
inline constexpr bool overlaid<metal_medium_parameters> = true;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
consteval auto lane_of() -> Lane {
    if constexpr (std::is_integral_v<Value> || std::is_enum_v<Value>) {
        return Lane::whole;
    } else if constexpr (std::is_class_v<Value> || std::is_pointer_v<Value>) {
        return Lane::other;
    } else if constexpr (requires(const Value& value) { value[0]; }) {
        return lane_of<std::remove_cvref_t<decltype(std::declval<const Value&>()[0])>>();
    } else {
        return Lane::real;
    }
}

template <typename Value>
auto layout_of() -> const Layout& {
    if constexpr (requires { typename Value::value_type; }) {
        return layout_of<typename Value::value_type>();
    } else if constexpr (std::is_class_v<Value> && !overlaid<Value>) {
        static const auto fields = [] static {
            const Value record{};
            const auto& [... held] = record;
            const auto offset = [&](const auto& field) { return std::bit_cast<std::uintptr_t>(std::addressof(field)) - std::bit_cast<std::uintptr_t>(std::addressof(record)); };
            return std::array<Layout::Field, sizeof...(held)>{Layout::Field{.offset = offset(held), .content = &layout_of<std::remove_all_extents_t<std::remove_cvref_t<decltype(held)>>>()}...};
        }();
        static const auto shared = [] static {
            const auto first = fields.empty() ? Lane::other : fields.front().content->lane;
            return std::ranges::all_of(fields, [first](const Layout::Field& field) { return field.content->lane == first; }) ? first : Lane::other;
        }();
        static const Layout made{.size = sizeof(Value), .lane = shared, .fields = fields};
        return made;
    } else {
        static constexpr Layout made{.size = sizeof(Value), .lane = lane_of<Value>()};
        return made;
    }
}

template <typename Value>
    requires std::is_trivially_copyable_v<Value>
auto bytes(const Value& value) -> Inlined {
    const auto stored = std::as_bytes(std::span{&value, 1UZ});
    return {{stored.begin(), stored.end()}, &layout_of<Value>()};
}

auto agrees(const Layout& layout, MTLStructType* type) -> bool;

}

#pragma clang assume_nonnull end
