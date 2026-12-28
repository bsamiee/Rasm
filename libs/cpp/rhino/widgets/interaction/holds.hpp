#pragma once

#include <cstdint>
#include <expected>
#include <flat_map>
#include <memory>
#include <optional>
#include <span>
#include <utility>
#include <vector>

#include "captures.hpp"
#include "constraints.hpp"
#include "inversions.hpp"
#include "magnets.hpp"
#include "pointers.hpp"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/lists/scenes.hpp"
#include "rhino/widgets/styles/transitions.hpp"
#include "steps.hpp"

namespace rhino::widgets {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::uint32_t hold_inputs = 1U << std::to_underlying(rhino_input_kind_hold);

// --- [TYPES] ---------------------------------------------------------------------------

struct Drag {
    Guide guide;
    Drag_base base;
    std::vector<double> initials;
    std::vector<double> workspace;
    std::vector<Motion_start> motions;
    std::vector<std::optional<Rail_position>> rail_candidates{};
    std::vector<rhino_motion> outer;
    std::vector<rhino_range> frames;
    std::vector<std::uint32_t> order;
    std::vector<std::uint32_t> joined{};
    std::vector<std::uint32_t> candidates{};
    std::optional<Anchors> anchors{};
    std::optional<Held_snap> snap{};
    ON_Xform inverse;
    ON_3dPoint start;
    ON_3dPoint sampled;
    ON_3dPoint geared;
    ON_2dPoint screen{};
    std::optional<ON_2dVector> pull{};
    std::optional<Snap_grid> grid{};
    std::uint32_t part;
    std::uint32_t primary;
    bool clamped{};
};

struct Part_origin {
    std::shared_ptr<const Rows> rows;
    std::uint32_t part;
};

struct Pointer_observation {
    Clock::time_point at;
    rhino_display_pointer pointer;
};

struct Holding {
    std::shared_ptr<List> list;
    Lowering lowering;
    std::flat_map<std::uint32_t, double> increments;
    std::optional<Drag> drag{};
    std::uint32_t document;
    ON_UUID viewport{};
    std::optional<Part_origin> origin{};
    std::shared_ptr<Authority> authority{};
    std::optional<Edit_sample> accepted{};
    std::optional<Pointer_observation> observation{};

    auto part() const -> std::optional<std::uint32_t> {
        return drag ? list->part_from(*drag->base.snapshot.rows, drag->part) : origin.and_then([this](const Part_origin& held) { return list->part_from(*held.rows, held.part); });
    }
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

auto contact_of(const Holding& held) -> std::optional<rhino_display_contact>;

// --- [MOVING]

auto move(Holding& held, const CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<void, values::Rhino_error>;

auto apply_move(Holding& held, const CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<ON_Xform, values::Rhino_error>;

auto apply_move(Holding& held, const ON_Xform& from_start, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto apply_move(Holding& held, std::uint32_t component, double value, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto apply_move(Holding& held, rhino_range columns, std::span<const double> requested, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto resolve(Holding& held, std::span<const std::uint32_t> components, std::span<const double> requested, std::span<double> resolved) -> std::expected<void, values::Rhino_error>;

// --- [ENDING]

auto drop(Hold held, Clock::time_point now, std::optional<CRhinoObject*&> replacement = std::nullopt) -> std::expected<void, values::Rhino_error>;

auto dismiss(Hold held, Clock::time_point now) -> void;

auto gizmo(Scene& state, std::shared_ptr<List> list, const CRhinoDoc& document, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto drag(Scene& state,
    const std::shared_ptr<List>& list,
    std::uint32_t part,
    const CRhinoDoc& document,
    const CRhinoMouseEventArgs& mouse,
    Clock::time_point now,
    const std::shared_ptr<Authority>& authority = {}) -> std::optional<CRhinoCommand::result>;

}
