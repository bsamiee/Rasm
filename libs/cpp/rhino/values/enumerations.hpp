#pragma once

#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>
#include <magic_enum/magic_enum_switch.hpp>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <expected>
#include <optional>
#include <ranges>
#include <type_traits>
#include <utility>

#include "rhino/values/errors.hpp"

namespace rhino::values {

// --- [MODELS] --------------------------------------------------------------------------

template <typename Encoded, typename Decoded>
struct Row {
    Encoded encoded;
    Decoded decoded;
};

template <typename Encoded, typename Decoded, std::size_t Count>
struct Correspondence {
    std::array<Row<Encoded, Decoded>, Count> rows;

    constexpr auto decode(Encoded value) const noexcept -> std::expected<Decoded, Rhino_error> {
        const auto found = std::ranges::find(rows, value, &Row<Encoded, Decoded>::encoded);
        return found == rows.end() ? std::unexpected{Rhino_error::invalid} : std::expected<Decoded, Rhino_error>{found->decoded};
    }

    constexpr auto encode(Decoded value) const noexcept -> std::optional<Encoded> {
        const auto found = std::ranges::find(rows, value, &Row<Encoded, Decoded>::decoded);
        return found == rows.end() ? std::nullopt : std::optional{found->encoded};
    }
};

template <typename Encoded, typename Decoded, std::same_as<Row<Encoded, Decoded>>... Rest>
Correspondence(Row<Encoded, Decoded>, Rest...) -> Correspondence<Encoded, Decoded, 1 + sizeof...(Rest)>;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ENUMERATIONS]

template <typename Enumeration>
    requires std::is_enum_v<Enumeration>
constexpr auto enumerator_of(Enumeration value) noexcept -> std::expected<Enumeration, Rhino_error> {
    return magic_enum::enum_contains(value) ? std::expected<Enumeration, Rhino_error>{value} : std::unexpected{Rhino_error::invalid};
}

template <typename Enumeration, typename Cases>
    requires std::is_enum_v<Enumeration>
constexpr auto visit_enumerator(Enumeration value, Cases cases) {
    return magic_enum::enum_switch(cases, value, std::unexpected{Rhino_error::invalid});
}

// --- [FLAG_SETS]

template <typename Flags>
    requires std::is_enum_v<Flags>
constexpr auto flag_set_of(Flags mask) noexcept -> std::expected<Flags, Rhino_error> {
    return magic_enum::enum_flags_contains(mask) ? std::expected<Flags, Rhino_error>{mask} : std::unexpected{Rhino_error::invalid};
}

template <std::ranges::input_range Rows, typename Flags = decltype(std::ranges::range_value_t<Rows>::encoded)>
    requires std::is_enum_v<Flags> && std::same_as<std::ranges::range_value_t<Rows>, Row<Flags, bool>>
constexpr auto held_flags(Rows&& rows) -> Flags {
    return static_cast<Flags>(std::ranges::fold_left(
        std::forward<Rows>(rows), std::underlying_type_t<Flags>{}, [](std::underlying_type_t<Flags> held, const Row<Flags, bool>& row) static {
            return row.decoded ? static_cast<std::underlying_type_t<Flags>>(held | std::to_underlying(row.encoded)) : held;
        }));
}

}
