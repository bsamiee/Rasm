#pragma once

#include <cstdint>
#include <optional>
#include <ranges>
#include <span>

#include "readers.hpp"
#include "rhino/identities.h"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Depth : std::uint8_t { every, tested, front };

struct Selection {
    std::optional<std::uint32_t> inputs{};
    std::span<const std::uint32_t> culled{};
    std::optional<rhino_range> parts{};
    Depth depth{};
    bool responsive{};
    bool preview{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STATES]

auto parts_of(const List_snapshot& list, const Selection& selection) noexcept -> rhino_range;

auto is_selected(const Reader& reader, const Selection& selection) -> bool;

// --- [LISTS]

inline auto selected(const List_snapshot& list [[clang::lifetimebound]], Evaluation& evaluation [[clang::lifetimebound]], const Selection& selection) {
    return indices_of(parts_of(list, selection))
           | std::views::transform([&list, &evaluation](std::uint32_t part) { return Reader{list, evaluation, part}; })
           | std::views::filter([selection](const Reader& reader) { return is_selected(reader, selection) && !is_disabled(reader.list(), reader.part()); });
}

}
