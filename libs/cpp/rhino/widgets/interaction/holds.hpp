#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "captures.hpp"
#include "constraints.hpp"
#include "pointers.hpp"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/lists/scenes.hpp"
#include "rhino/widgets/motion/motions.hpp"
#include "rhino/widgets/motion/rails.hpp"
#include "rhino/widgets/styles/transitions.hpp"
#include "steps.hpp"

namespace rhino::widgets {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::uint32_t hold_inputs = 1U << std::to_underlying(rhino_input_kind_hold);

// --- [TYPES] ---------------------------------------------------------------------------

struct Motion_axes {
    ON_Plane plane;
    std::array<ON_3dVector, coordinates> directions;
    std::array<std::size_t, coordinates> slots;
    std::size_t count;

    auto axes() const [[clang::lifetimebound]] -> std::span<const std::size_t> { return std::span{slots}.first(count); }
};

struct Rail_position {
    double parameter;
    double fraction;
};

struct Motion_start {
    Motion_axes frame;
    ON_Xform inverse;
    ON_3dPoint station;
    std::optional<Track> track{};
    std::optional<double> length{};
    std::optional<Rail_position> rail_position{};

    static auto at(const Reader& reader, const rhino_motion& motion, std::span<const double> initials) -> Motion_start;
};

struct Sample {
    ON_Line ray;
    std::optional<std::array<ON_3dVector, 2>> trackball;
    std::optional<ON_Xform> transform{};
    bool constrained{};
    bool snapped{};
    bool reacquire{};
};

struct Located_ruler {
    std::uint32_t primitive;
    std::reference_wrapper<const rhino_ruler> row;
};

struct Snap_candidate {
    double value;
    std::optional<std::uint32_t> landmark{};
    std::optional<std::uint32_t> ruler{};
    ON_2dPoint point{};
};

struct Magnet {
    std::shared_ptr<const Rows> rows;
    std::optional<std::uint32_t> landmark;
    std::optional<std::uint32_t> ruler;
    std::uint32_t component;
    double value;

    auto operator==(const Magnet& other) const -> bool {
        return rows == other.rows && landmark == other.landmark && ruler == other.ruler && component == other.component && identical(value, other.value);
    }
};

struct Held_snap {
    ON_3dPoint at;
    ON_wString name;
    std::optional<Magnet> magnet{};
};

struct Anchor_key {
    std::shared_ptr<const Rows> rows;
    ON_Xform before;
    ON_3dPoint after;
    ON_Interval limit;
    std::uint32_t component;
    std::uint64_t held;
    std::uint64_t marks;

    auto operator==(const Anchor_key&) const -> bool = default;
};

struct Anchors {
    Anchor_key key;
    std::vector<Snap_candidate> points;
};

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

// --- [TURNS]

inline auto signed_turn(const ON_3dVector& from, const ON_3dVector& to, const ON_3dVector& axis) noexcept -> double {
    const ON_3dVector start = from.UnitVector();
    const ON_3dVector end = to.UnitVector();
    return std::atan2(ON_CrossProduct(start, end) * axis, start * end);
}

inline auto stepped_turn(const ON_Plane& base, const ON_3dVector& axis, const ON_3dVector& from, const ON_3dVector& to, double step) -> std::optional<ON_Plane> {
    ON_Plane plane = base;
    return plane.Rotate(stepped(signed_turn(from, to, axis), step), axis, base.origin) ? std::optional{plane} : std::nullopt;
}

// --- [PLACEMENTS]

auto motion_xform_of(std::span<const rhino_motion> motions, std::invocable<const rhino_motion&> auto transform) -> ON_Xform {
    return std::ranges::fold_left(motions | std::views::transform(transform), ON_Xform::IdentityTransformation, std::multiplies{});
}

auto motion_xform_of(const Reader& reader, std::span<const rhino_motion> motions, std::span<const double> values) -> ON_Xform;

auto outer_of(const Reader& reader) -> std::vector<rhino_motion>;

auto carriers_of(const Rows& rows [[clang::lifetimebound]], std::uint32_t part) -> std::span<const rhino_motion>;

// --- [INVERSES]

auto motion_input_of(const Reader& reader, const rhino_motion& motion, std::size_t index, double placed) -> std::optional<double>;

auto invert(const Reader& reader,
    const Drag& drag,
    const Sample& sample,
    std::span<const double> currents,
    std::span<double> requested,
    const std::flat_map<std::uint32_t, double>& increments,
    std::span<std::optional<Rail_position>> rail_candidates) -> std::expected<void, values::Rhino_error>;

// --- [MAGNETS]

inline auto rulers_of(const Rows& rows [[clang::lifetimebound]], std::optional<std::uint32_t> part, std::uint32_t component) {
    const auto motions = drag_motions(rows, part);
    return rows.rulers | std::views::transform([&rows](std::uint32_t primitive) {
        const auto ruler = as<rhino_ruler>(rows.primitives[primitive]);
        return Located_ruler{.primitive = primitive, .row = std::cref(*ruler)};
    }) | std::views::filter([motions, component](const Located_ruler& located) {
        const rhino_ruler& ruler = located.row;
        return contains(ruler.component, component) || std::ranges::any_of(motions, [&](const rhino_motion& motion) {
            return motion.kind == rhino_motion_kind_along && contains(motion.components, component) && ruler.rail == motion.rail;
        });
    });
}

auto name_of(const Reader& reader, const Magnet& magnet, std::optional<const CRhinoDoc&> document) -> ON_wString;

auto attract(const Reader& reader, const Reader& base, Drag& drag, std::uint32_t component, std::span<double> trial, const ON_Interval& limit) -> std::optional<Magnet>;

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
