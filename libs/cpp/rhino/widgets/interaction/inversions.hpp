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
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "drags.hpp"
#include "rhino/errors.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/motion/rails.hpp"
#include "steps.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Drag;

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

}
