#pragma once

#include <magic_enum/magic_enum_flags.hpp>

#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <span>

#include "data/outcomes/borrowed.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/geometry.h"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/rows.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

class Reader;
struct View;

struct Part_frame {
    ON_Xform xform;
    ON_Xform sized;
    ON_Xform inverse;
    ON_3dPoint origin{};
    ON_3dVector offset{};
    double rotation{};
    double point{};
    bool ahead{};

    auto placed(std::uint32_t copy) const -> ON_Xform;

    auto origin_at(std::uint32_t copy) const -> ON_3dPoint { return copy == 0U ? origin : sized * ON_3dPoint{static_cast<double>(copy) * offset}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

inline auto axes_of(const ON_Plane& plane) { return std::array{plane.xaxis, plane.yaxis, plane.zaxis}; }

inline auto frame_of(const rhino_plane& plane) -> ON_Plane {
    return ON_Plane{std::bit_cast<ON_3dPoint>(plane.origin), std::bit_cast<ON_3dVector>(plane.xaxis), std::bit_cast<ON_3dVector>(plane.yaxis)};
}

constexpr auto rides(const rhino_motion& motion) noexcept -> bool { return motion.kind == rhino_motion_kind_along || motion.kind == rhino_motion_kind_outward; }

inline auto rail_of(const Rows& rows [[clang::lifetimebound]], const rhino_motion& motion) -> std::optional<const rhino_rail&> {
    return data::outcomes::borrowed(rides(motion) ? &rows.rails[motion.rail] : nullptr);
}

constexpr auto moves_plane(const rhino_motion& motion) noexcept -> bool { return !rides(motion) && motion.components.count >= plane_components; }

constexpr auto turns_about_origin(const rhino_motion& motion) noexcept -> bool {
    return moves_plane(motion) && motion.kind == rhino_motion_kind_rotate && magic_enum::enum_flags_test(motion.flags, rhino_motion_flags_about_origin);
}

auto plane_at(std::invocable<std::size_t> auto component) -> ON_Plane {
    const auto at = [&component](std::size_t first) { return ON_3dVector{component(first), component(first + 1U), component(first + 2U)}; };
    return ON_Plane{ON_3dPoint{at(0U)}, at(coordinates), at(2U * coordinates)};
}

inline auto drag_motions(const Rows& rows [[clang::lifetimebound]], std::optional<std::uint32_t> part) -> std::span<const rhino_motion> {
    return drag_slice(rows, part, rows.motions, &rhino_drag::motions);
}

// --- [MOTIONS]

auto frame_at(const Reader& reader, const rhino_plane& axes, const rhino_place& origin) -> ON_Plane;

auto motion_value_of(const Reader& reader, const rhino_motion& motion, std::size_t index, double value) -> double;

auto station_of(const Reader& reader, const rhino_motion& motion) -> ON_Plane;

auto pull_of(const Reader& reader) -> ON_2dVector;

auto motion_of(const Reader& reader, const rhino_motion& motion, std::span<const double> values) -> ON_Xform;

auto framing_of(const Reader& reader) -> ON_Xform;

auto part_frame_of(const Reader& reader, const View& view) -> Part_frame;

auto sight_alignment(const Reader& reader, const ON_3dVector& axis) -> std::optional<double>;

auto faces_eye(const Reader& reader) -> bool;

}
