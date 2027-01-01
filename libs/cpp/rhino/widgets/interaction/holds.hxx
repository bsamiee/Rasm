#pragma once

#include <cstdint>
#include <expected>
#include <flat_map>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "rhino/errors.hxx"
#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hxx"
#include "rhino/widgets/lists/rows.hxx"

#include "drags.hxx"
#include "events.hxx"
#include "pointers.hxx"

namespace rhino::widgets {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::uint32_t hold_inputs = 1U << std::to_underlying(rhino_input_kind_hold);

// --- [TYPES] ---------------------------------------------------------------------------

struct Pointer_observation {
    Clock::time_point at;
    rhino_display_pointer pointer;
};

struct Holding {
    Holding(std::shared_ptr<List> source, std::flat_map<std::uint32_t, double> steps, std::optional<std::uint32_t> target, std::shared_ptr<Authority> capture);

    const std::shared_ptr<List> list;
    const std::shared_ptr<Authority> authority;
    const std::flat_map<std::uint32_t, double> increments;
    Lowering lowering;
    std::optional<Drag> drag{};
    ON_UUID viewport{};
    std::shared_ptr<const Edit_sample> accepted{};
    std::optional<Pointer_observation> observation{};

    auto part() const -> std::optional<std::uint32_t> { return authority->part(*list); }

    auto writable_columns() const [[clang::lifetimebound]] {
        return increments.keys()
               | std::views::filter([this](std::uint32_t column) { return !is_locked(*list->rows, column) && !list->values[column].external && !authority->superseded_columns.contains(column); });
    }

    auto contact() const -> rhino_display_contact;
};

struct Cancel_hold {
    auto operator()(Holding* _Nonnull held) const noexcept -> void;
};

struct Hold final : std::unique_ptr<Holding, Cancel_hold> {
    using unique_ptr::unique_ptr;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PRESSING]

auto press(const std::shared_ptr<List>& list,
    std::uint32_t part,
    const Pointer& pointer,
    std::uint32_t document,
    std::optional<const CRhinoViewport&> viewport = std::nullopt,
    const std::shared_ptr<Authority>& authority = {}) -> std::expected<Hold, values::Rhino_error>;

auto press(const std::shared_ptr<List>& list,
    std::span<const std::uint32_t> components,
    std::uint32_t document,
    Clock::time_point now,
    std::optional<std::uint32_t> part = std::nullopt,
    const std::shared_ptr<Authority>& authority = {}) -> std::expected<Hold, values::Rhino_error>;

auto record(Holding& held, const CRhinoViewport& viewport, const Pointer& pointer) -> void;

// --- [MOVING]

auto move(Holding& held, const CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<void, values::Rhino_error>;

auto apply_move(Holding& held, const CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<ON_Xform, values::Rhino_error>;

auto apply_move(Holding& held, const ON_Xform& from_start, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto apply_move(Holding& held, std::uint32_t component, double value, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto apply_move(Holding& held, rhino_range columns, std::span<const double> requested, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto apply_move(Holding& held, std::flat_map<std::uint32_t, double> selection) -> std::expected<void, values::Rhino_error>;

// --- [ENDING]

auto drop(Hold held, Clock::time_point now, std::optional<CRhinoObject*&> replacement = std::nullopt) -> std::expected<void, values::Rhino_error>;

auto dismiss(Hold held, Clock::time_point now) -> void;

}
