#pragma once

#include <algorithm>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "drags.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/motion/motions.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Drag;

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

// --- [OPERATIONS] ----------------------------------------------------------------------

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

}
