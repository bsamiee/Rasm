#pragma once

#include <Eigen/Core>
#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "data/outcomes/traversal.hpp"
#include "scene.h"

namespace geometry::meshes {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr auto absent = std::numeric_limits<std::uint32_t>::max();

// --- [TYPES] ---------------------------------------------------------------------------

struct Progress;
struct Shape;

struct Edge {
    std::array<std::uint32_t, 2> ends;
    std::array<std::uint32_t, 2> faces;
    Eigen::Vector3f normal;
    float turn;

    auto shared() const -> bool { return faces[1] != absent; }
};

struct Topology {
    std::vector<Edge> edges;
    std::vector<std::array<std::uint32_t, 3>> sides;
    std::vector<std::array<std::uint32_t, 3>> across;
    std::vector<Eigen::Vector3f> normals;
    std::vector<float> areas;

    auto beyond(std::uint32_t triangle, std::uint32_t side) const -> std::optional<std::uint32_t> {
        const auto corner = across[triangle][side];
        return corner != absent ? std::optional{corner} : std::nullopt;
    }
};

struct Bins {
    std::vector<std::size_t> starts;
    std::vector<std::uint32_t> items;

    auto of(std::size_t bin) const [[clang::lifetimebound]] -> std::span<const std::uint32_t> { return std::span{items}.subspan(starts[bin], starts[bin + 1UZ] - starts[bin]); }
};

struct Entry {
    std::uint32_t triangle;
    std::uint32_t side;
    Eigen::Vector3f weights;
};

struct Walk {
    std::uint32_t triangle;
    Eigen::Vector3f weights;
    Eigen::Vector3f heading;
    Eigen::Matrix<float, 3, 2> axes;
    float left;
    std::uint32_t crossings;
};

struct Disjoint_sets {
    std::vector<std::uint32_t> parents;

    explicit Disjoint_sets(std::size_t count)
        : parents(std::from_range, std::views::indices(static_cast<std::uint32_t>(count))) {}

    auto root(std::uint32_t member) -> std::uint32_t {
        return data::outcomes::iterate(member, [this](std::uint32_t at) {
            const auto above = parents[at];
            parents[at] = parents[above];
            return above == at ? std::nullopt : std::optional{parents[at]};
        });
    }

    auto join(std::uint32_t first, std::uint32_t second) -> void {
        const auto [low, high] = std::minmax({root(first), root(second)});
        parents[high] = low;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto connected(const Shape& shape, const Progress& progress) -> std::expected<Topology, mesh_status>;

auto entered(const Shape& shape, const Entry& from) -> std::optional<Entry>;

auto walked(const Shape& shape, const Walk& start) -> Walk;

// --- [SIDES]

template <int Rows>
auto share_along(const Eigen::Vector<float, Rows>& start, const Eigen::Vector<float, Rows>& end, const Eigen::Vector<float, Rows>& point) -> float {
    const Eigen::Vector<float, Rows> side = end - start;
    const float length = side.squaredNorm();
    return length > 0.0F ? std::clamp(side.dot(point - start) / length, 0.0F, 1.0F) : 0.0F;
}

inline auto on_side(std::uint32_t side, float share) -> Eigen::Vector3f { return (1.0F - share) * Eigen::Vector3f::Unit(side) + share * Eigen::Vector3f::Unit((side + 1U) % 3U); }

template <int Rows>
auto nearest_on_side(const Eigen::Matrix<float, Rows, 3>& corners, std::uint32_t side, const Eigen::Vector<float, Rows>& point) -> Eigen::Vector3f {
    return on_side(side, share_along<Rows>(corners.col(side), corners.col((side + 1U) % 3U), point));
}

template <int Rows>
auto nearest_on_rim(const Eigen::Matrix<float, Rows, 3>& corners, const Eigen::Vector<float, Rows>& point) -> Eigen::Vector3f {
    const std::array sides{nearest_on_side<Rows>(corners, 0U, point), nearest_on_side<Rows>(corners, 1U, point), nearest_on_side<Rows>(corners, 2U, point)};
    return *std::ranges::min_element(sides, {}, [&](const Eigen::Vector3f& weights) { return (corners * weights - point).squaredNorm(); });
}

}
