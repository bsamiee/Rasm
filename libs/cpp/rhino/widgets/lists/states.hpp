#pragma once

#include <cstdint>
#include <optional>
#include <span>

#include "rhino/widgets/lists.h"
#include "rhino/widgets/styles/transitions.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct List;
struct List_snapshot;

struct Press {
    std::uint32_t part;
    bool faulted;
    std::uint64_t hold{};

    auto operator==(const Press&) const -> bool = default;
};

struct Interaction {
    struct Pointer {
        unsigned int viewport;
        ON_2dPoint at;

        auto operator==(const Pointer&) const -> bool = default;
    };

    std::optional<Pointer> pointer{};
    std::optional<ON_3dPoint> station{};
    std::uint32_t modifiers{};
    std::optional<std::uint32_t> hovered{};
    unsigned int hover_viewport{};
    std::optional<std::uint32_t> focused{};
    unsigned int focus_viewport{};
    std::optional<Press> pressed{};

    auto held(std::uint64_t hold = 0U) const noexcept -> std::optional<std::uint32_t> {
        return pressed && (hold == 0U || pressed->hold == 0U || pressed->hold == hold) ? std::optional{pressed->part} : std::nullopt;
    }

    auto operator==(const Interaction&) const -> bool = default;
};

struct Mark_state {
    bool selected{};
    bool locked{};
    bool hidden{};
    std::optional<ON_Color> tint{};

    auto operator==(const Mark_state&) const -> bool = default;
};

struct Change {
    Clock::time_point at{};
    rhino_style_state from{};
    rhino_style_state to{};
    unsigned int hover_viewport{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STATES]

auto is_disabled(const List_snapshot& list, std::uint32_t part) -> bool;

auto state_of(const List_snapshot& list, std::uint32_t part, const Interaction& interaction, std::span<const double> values = {}) -> rhino_style_state;

auto change_state(List& list, std::uint32_t part, rhino_style_state from, rhino_style_state to, Clock::time_point now) -> void;

// --- [LISTS]

auto enter(List& list, const Interaction& next, Clock::time_point now) -> void;

auto mark(List& list, std::uint32_t part, Mark_state marked) noexcept -> void;

}
