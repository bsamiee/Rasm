#pragma once

#include <Eigen/Core>
#include <Eigen/Geometry>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <optional>
#include <ranges>

#include "data/outcomes/traversal.hpp"
#include "scene.hpp"

namespace geometry::meshes {

// --- [TYPES] ---------------------------------------------------------------------------

struct Exit {
    float length;
    std::uint32_t side;
    Eigen::Vector3f weights;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto inward(const Shape& shape, std::uint32_t triangle, std::uint32_t side) -> Eigen::Vector3f {
    const Eigen::Matrix3f corners = shape.corners(triangle);
    const Eigen::Vector3f along = (corners.col((side + 1U) % 3U) - corners.col(side)).stableNormalized();
    const Eigen::Vector3f opposite = corners.col((side + 2U) % 3U) - corners.col(side);
    return (opposite - along * along.dot(opposite)).stableNormalized();
}

inline auto rates(const Shape& shape, std::uint32_t triangle, const Eigen::Vector3f& heading) -> Eigen::Vector3f {
    const Eigen::Matrix3f corners = shape.corners(triangle);
    const auto rate = [&](std::uint32_t corner) {
        const auto side = (corner + 1U) % 3U;
        const Eigen::Vector3f within = inward(shape, triangle, side);
        const float height = within.dot(corners.col(corner) - corners.col(side));
        return height > 0.0F ? within.dot(heading) / height : 0.0F;
    };
    return {rate(0U), rate(1U), rate(2U)};
}

inline auto leaving(const Shape& shape, std::uint32_t triangle, const Eigen::Vector3f& weights, const Eigen::Vector3f& heading, float most) -> Exit {
    const Eigen::Vector3f change = rates(shape, triangle, heading);
    const auto until = [&](std::uint32_t corner) { return change[corner] < 0.0F ? std::max(0.0F, weights[corner]) / -change[corner] : std::numeric_limits<float>::infinity(); };
    const auto first = std::ranges::min(std::views::indices(3U), {}, until);
    const float length = std::min(until(first), most);
    Eigen::Vector3f reached = (weights + length * change).cwiseMax(0.0F);
    reached[first] = until(first) <= most ? 0.0F : reached[first];
    return {.length = length, .side = until(first) <= most ? (first + 1U) % 3U : absent, .weights = reached / reached.sum()};
}

inline auto beyond(const Topology& edges, std::uint32_t triangle, std::uint32_t side) -> std::optional<std::uint32_t> {
    const auto& edge = edges.edges[edges.sides[triangle][side]];
    return edge.uses == 2U ? std::optional{edge.faces[0] == triangle ? edge.faces[1] : edge.faces[0]} : std::nullopt;
}

inline auto shared_side(const Topology& edges, std::uint32_t triangle, std::uint32_t edge) -> std::uint32_t {
    return static_cast<std::uint32_t>(std::ranges::distance(edges.sides[triangle].begin(), std::ranges::find(edges.sides[triangle], edge)));
}

inline auto carried(const Shape& shape, std::uint32_t from, const Eigen::Vector3f& weights, std::uint32_t to) -> Eigen::Vector3f {
    const auto share = [&](std::size_t corner) {
        const auto point = shape.triangles[to][corner];
        return std::ranges::fold_left(
            std::views::indices(3UZ), 0.0F, [&](float held, std::size_t index) { return held + (shape.triangles[from][index] == point ? weights[static_cast<Eigen::Index>(index)] : 0.0F); });
    };
    return {share(0UZ), share(1UZ), share(2UZ)};
}

inline auto entered(const Shape& shape, const Topology& edges, const Entry& from) -> std::optional<Entry> {
    struct Passage {
        std::optional<Entry> at;
        std::uint32_t left;
    };

    constexpr std::uint32_t most_flat = 32U;
    const auto over = [&](const Entry& at) {
        return beyond(edges, at.triangle, at.side).transform([&](std::uint32_t other) {
            return Entry{.triangle = other, .side = shared_side(edges, other, edges.sides[at.triangle][at.side]), .weights = carried(shape, at.triangle, at.weights, other)};
        });
    };
    const auto through = [&](const Entry& at) {
        const Eigen::Matrix3f corners = shape.corners(at.triangle);
        const Eigen::Vector3f place = corners * at.weights;
        const auto onto = [&](std::uint32_t side) {
            const auto next = (side + 1U) % 3U;
            const Eigen::Vector3f along = corners.col(next) - corners.col(side);
            const float length = along.squaredNorm();
            const float share = length > 0.0F ? std::clamp(along.dot(place - corners.col(side)) / length, 0.0F, 1.0F) : 0.0F;
            return Entry{.triangle = at.triangle, .side = side, .weights = (1.0F - share) * Eigen::Vector3f::Unit(side) + share * Eigen::Vector3f::Unit(next)};
        };
        const auto away = [&](const Entry& held) { return (corners * held.weights - place).squaredNorm(); };
        return std::ranges::min(onto((at.side + 1U) % 3U), onto((at.side + 2U) % 3U), {}, away);
    };
    return data::outcomes::iterate(Passage{.at = over(from), .left = most_flat}, [&](const Passage& held) -> std::optional<Passage> {
        const bool flat = held.at && held.left > 0U && edges.areas[held.at->triangle] == 0.0F;
        return flat ? std::optional{Passage{.at = over(through(*held.at)), .left = held.left - 1U}} : std::nullopt;
    }).at;
}

inline auto walked(const Shape& shape, const Walk& start) -> Walk {
    const auto& edges = shape.edges();
    return data::outcomes::iterate(start, [&](const Walk& at) -> std::optional<Walk> {
        const auto exit = leaving(shape, at.triangle, at.weights, at.heading, at.left);
        const auto next = exit.side != absent && at.crossings > 0U ? entered(shape, edges, {.triangle = at.triangle, .side = exit.side, .weights = exit.weights}) : std::nullopt;
        const auto crossed = [&](const Entry& entry) {
            const auto edge = edges.sides[at.triangle][exit.side];
            const Eigen::Vector3f along = (shape.points[edges.edges[edge].ends[1]] - shape.points[edges.edges[edge].ends[0]]).stableNormalized();
            const Eigen::Matrix3f turn = along * along.transpose() - inward(shape, entry.triangle, entry.side) * inward(shape, at.triangle, exit.side).transpose();
            return Walk{
                .triangle = entry.triangle,
                .weights = entry.weights,
                .heading = (turn * at.heading).stableNormalized(),
                .axes = turn * at.axes,
                .left = at.left - exit.length,
                .crossings = at.crossings - 1U
            };
        };
        const auto stopped = [&] {
            return Walk{.triangle = at.triangle, .weights = exit.weights, .heading = at.heading, .axes = at.axes, .left = exit.side == absent ? 0.0F : at.left - exit.length, .crossings = 0U};
        };
        return at.left <= 0.0F || (at.crossings == 0U && !next) ? std::nullopt : std::optional{next ? crossed(*next) : stopped()};
    });
}

}
