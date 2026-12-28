#pragma once

#include <Eigen/Core>
#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "data/outcomes/traversal.hpp"

namespace geometry::meshes {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr auto absent = std::numeric_limits<std::uint32_t>::max();

// --- [TYPES] ---------------------------------------------------------------------------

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

struct Fans {
    std::vector<std::uint32_t> starts;
    std::vector<std::uint32_t> corners;

    auto of(std::uint32_t point) const [[clang::lifetimebound]] -> std::span<const std::uint32_t> { return std::span{corners}.subspan(starts[point], starts[point + 1U] - starts[point]); }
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

auto connected(const Shape& shape) -> Topology;

auto fanned(const Shape& shape) -> Fans;

}
