#pragma once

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
#include <variant>
#include <vector>

#include "guides.hpp"
#include "rhino/errors.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/motion/rails.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Planar_grid {
    ON_Plane plane;
    double spacing;
};

struct Snap_grid : std::variant<ON_Line, Planar_grid> {
    using variant::variant;

    auto snapped(const ON_3dPoint& point) const -> ON_3dPoint;
};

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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STEPS]

inline auto stepped(double value, double increment) noexcept -> double {
    const double snapped = increment > 0.0 ? std::round(value / increment) * increment : value;
    return std::isfinite(snapped) ? snapped : value;
}

auto tick_value_of(const Reader& reader, std::uint32_t component, double value, bool major) -> std::optional<double>;

auto format_of(const List& list [[clang::lifetimebound]], std::uint32_t component) -> const rhino_format&;

constexpr auto discrete(const rhino_format& format) noexcept -> bool { return format.kind == rhino_format_kind_item || (format.kind == rhino_format_kind_number && format.digits == 0); }

auto stepped_component(const List& list, std::uint32_t part) -> std::optional<std::uint32_t>;

auto increment_of(const Reader& reader, std::uint32_t component) -> double;

inline auto increment_of(const std::flat_map<std::uint32_t, double>& increments, std::uint32_t component) -> double {
    const auto found = increments.find(component);
    return found == increments.end() ? 0.0 : found->second;
}

auto increments_across(const List& list, std::uint32_t component) -> double;

auto round_to(const rhino_component& component, double increment, double value, double steps) -> double;

auto crosses_step(const Rows& rows, std::uint32_t component, double from, double to) -> bool;

auto step_value(const List& list, std::uint32_t component, double value, double steps) -> double;

auto rest_of(const List_snapshot& list, std::uint32_t component) -> std::optional<double>;

auto gear_of(std::uint32_t modifiers) -> double;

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

// --- [SNAPS]

auto name_of(const Reader& reader, const Magnet& magnet, std::optional<const CRhinoDoc&> document) -> ON_wString;

auto attract(const Reader& reader, const Reader& base, Drag& drag, std::uint32_t component, std::span<double> trial, const ON_Interval& limit) -> std::optional<Magnet>;

}
