#pragma once

#include <cmath>
#include <cstdint>
#include <flat_map>
#include <optional>
#include <variant>

#include "pointers.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/rows.hpp"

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

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto stepped(double value, double increment) noexcept -> double {
    const double snapped = increment > 0.0 ? std::round(value / increment) * increment : value;
    return std::isfinite(snapped) ? snapped : value;
}

// --- [TICKS]

auto tick_of(const Reader& reader, std::uint32_t component, bool major = false) -> std::optional<double>;

auto tick_value_of(const Reader& reader, std::uint32_t component, double value, bool major) -> std::optional<double>;

// --- [INCREMENTS]

auto format_of(const List& list [[clang::lifetimebound]], std::uint32_t component) -> const rhino_format&;

constexpr auto discrete(const rhino_format& format) noexcept -> bool { return format.kind == rhino_format_kind_item || (format.kind == rhino_format_kind_number && format.digits == 0); }

auto stepped_component(const List& list, std::uint32_t part) -> std::optional<std::uint32_t>;

auto increment_of(const Reader& reader, std::uint32_t component) -> double;

inline auto increment_of(const std::flat_map<std::uint32_t, double>& increments, std::uint32_t component) -> double {
    const auto found = increments.find(component);
    return found == increments.end() ? 0.0 : found->second;
}

auto increments_across(const List& list, std::uint32_t component) -> double;

auto steps_of(const rhino_component& component, double increment, double value) -> std::optional<double>;

auto round_to(const rhino_component& component, double increment, double value, double steps) -> double;

auto crosses_step(const Rows& rows, std::uint32_t component, double from, double to) -> bool;

auto step_value(const List& list, std::uint32_t component, double value, double steps) -> double;

auto rest_of(const List_snapshot& list, std::uint32_t component) -> std::optional<double>;

auto gear_of(std::uint32_t modifiers) -> double;

}
