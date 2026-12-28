#include "topology.hpp"

#include <oneapi/tbb/parallel_sort.h>

#include <Eigen/Core>
#include <Eigen/Geometry>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <numbers>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "data/outcomes/traversal.hpp"
#include "scene.hpp"

namespace geometry::meshes {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Half_edge {
    std::array<std::uint32_t, 2> ends;
    std::uint32_t triangle;
    std::uint32_t corner;

    auto operator<=>(const Half_edge&) const = default;
};

struct Fold {
    float angle;
    float sense;
};

struct Meeting {
    std::uint32_t half;
    float swept;
};

struct Sliver {
    std::uint32_t triangle;
    std::uint32_t left;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto halves_of(const Shape& shape) -> std::vector<Half_edge> {
    std::vector<Half_edge> halves(3UZ * shape.triangles.size());
    each(halves.size(), sites_per_task, [&](std::size_t index) {
        const auto corner = index % 3UZ;
        const auto& corners = shape.triangles[index / 3UZ];
        const auto [low, high] = std::minmax({corners[corner], corners[(corner + 1UZ) % 3UZ]});
        halves[index] = {.ends = {low, high}, .triangle = static_cast<std::uint32_t>(index / 3UZ), .corner = static_cast<std::uint32_t>(corner)};
    });
    oneapi::tbb::parallel_sort(halves);
    return halves;
}

// --- [PAIRS]

auto together(std::span<const Half_edge> halves, std::uint32_t index) -> std::ranges::iota_view<std::uint32_t, std::uint32_t> {
    const auto same = [&](std::uint32_t other) { return halves[other].ends == halves[index].ends; };
    const auto before = std::ranges::distance(std::views::indices(index) | std::views::reverse | std::views::take_while(same));
    const auto after = std::ranges::distance(std::views::iota(index, static_cast<std::uint32_t>(halves.size())) | std::views::take_while(same));
    return {index - static_cast<std::uint32_t>(before), index + static_cast<std::uint32_t>(after)};
}

auto lying(const Shape& shape, const Topology& made, const Half_edge& half) -> Fold {
    const Eigen::Vector3f start = shape.points[half.ends[0]];
    const Eigen::Vector3f along = (shape.points[half.ends[1]] - start).stableNormalized();
    const Eigen::Vector3f right = along.unitOrthogonal();
    const Eigen::Vector3f inside = shape.points[shape.triangles[half.triangle][(half.corner + 2U) % 3U]] - start;
    return {.angle = std::atan2(along.cross(right).dot(inside), right.dot(inside)), .sense = along.cross(inside).dot(made.normals[half.triangle]) < 0.0F ? -1.0F : 1.0F};
}

auto faced(const Shape& shape, const Topology& made, std::span<const Half_edge> halves, std::ranges::iota_view<std::uint32_t, std::uint32_t> meeting, std::uint32_t index)
    -> std::optional<std::uint32_t> {
    constexpr auto closed = 1.0e-3F;
    constexpr auto circle = 2.0F * std::numbers::pi_v<float>;
    const auto from = lying(shape, made, halves[index]);
    const auto swept = [&](std::uint32_t other) -> std::optional<Meeting> {
        const auto to = lying(shape, made, halves[other]);
        const float turn = from.sense * (to.angle - from.angle) + closed;
        const bool facing = other != index && made.areas[halves[other].triangle] > 0.0F && to.sense * from.sense < 0.0F;
        return facing ? std::optional{Meeting{.half = other, .swept = turn - circle * std::floor(turn / circle)}} : std::nullopt;
    };
    const auto nearest = std::ranges::fold_left(meeting | std::views::transform(swept) | std::views::join,
        Meeting{.half = absent, .swept = 2.0F * circle},
        [](const Meeting& held, const Meeting& next) static { return next.swept < held.swept ? next : held; });
    return nearest.half != absent && made.areas[halves[index].triangle] > 0.0F ? std::optional{nearest.half} : std::nullopt;
}

auto partner(const Shape& shape, const Topology& made, std::span<const Half_edge> halves, std::uint32_t index) -> std::uint32_t {
    const auto meeting = together(halves, index);
    const auto crowded = [&] {
        return faced(shape, made, halves, meeting, index)
            .and_then([&](std::uint32_t other) { return faced(shape, made, halves, meeting, other).transform([&](std::uint32_t back) { return back == index ? other : absent; }); })
            .value_or(absent);
    };
    return meeting.size() == 1U ? absent : meeting.size() == 2U ? meeting.front() + meeting.back() - index : crowded();
}

// --- [EDGES]

auto edge_normal(const Shape& shape, const Topology& made, const Half_edge& half) -> Eigen::Vector3f {
    const auto between = [&] -> Eigen::Vector3f { return (shape.corner_normal(half.triangle, half.corner) + shape.corner_normal(half.triangle, (half.corner + 1U) % 3U)).stableNormalized(); };
    return shape.normals.empty() ? made.normals[half.triangle] : between();
}

auto free_edge(const Shape& shape, const Topology& made, const Half_edge& half) -> Edge {
    return {.ends = half.ends, .faces = {half.triangle, absent}, .normal = edge_normal(shape, made, half), .turn = 0.0F};
}

auto shared_edge(const Shape& shape, const Topology& made, const Half_edge& first, const Half_edge& second) -> Edge {
    const Eigen::Vector3f here = edge_normal(shape, made, first);
    const Eigen::Vector3f there = edge_normal(shape, made, second);
    const Eigen::Vector3f start = shape.points[first.ends[0]];
    const Eigen::Vector3f along = (shape.points[first.ends[1]] - start).stableNormalized();
    const auto inward = [&](const Half_edge& half) -> Eigen::Vector3f {
        const Eigen::Vector3f inside = shape.points[shape.triangles[half.triangle][(half.corner + 2U) % 3U]] - start;
        return inside - along * along.dot(inside);
    };
    const float angle = std::atan2(here.cross(there).norm(), here.dot(there));
    return {
        .ends = first.ends,
        .faces = {first.triangle, second.triangle},
        .normal = (here + there).stableNormalized(),
        .turn = first.ends[0] != first.ends[1] ? std::copysign(angle, (inward(second) - inward(first)).dot(there - here)) : 0.0F
    };
}

}

auto connected(const Shape& shape) -> Topology {
    constexpr auto flat_share = 1.0e-5F;
    const auto count = shape.triangles.size();
    Topology made{
        .edges = {},
        .sides = std::vector(count, std::array{absent, absent, absent}),
        .across = std::vector(count, std::array{absent, absent, absent}),
        .normals = std::vector<Eigen::Vector3f>(count),
        .areas = std::vector<float>(count)
    };
    std::vector<std::uint32_t> longest(count, absent);
    each(count, sites_per_task, [&](std::size_t triangle) {
        const Eigen::Matrix3f places = shape.corners(static_cast<std::uint32_t>(triangle));
        const Eigen::Vector3f lengths{(places.col(1) - places.col(0)).norm(), (places.col(2) - places.col(1)).norm(), (places.col(0) - places.col(2)).norm()};
        const Eigen::Vector3f face = shape.face(static_cast<std::uint32_t>(triangle));
        const float size = lengths.maxCoeff();
        const float doubled = face.norm();
        const bool flat = !(doubled > flat_share * size * size);
        made.normals[triangle] = flat ? Eigen::Vector3f::Zero() : Eigen::Vector3f{face / doubled};
        made.areas[triangle] = flat ? 0.0F : 0.5F * doubled;
        longest[triangle] = flat ? static_cast<std::uint32_t>(std::distance(lengths.begin(), std::ranges::max_element(lengths))) : absent;
    });

    const auto halves = halves_of(shape);
    std::vector<std::uint32_t> partners(halves.size());
    each(halves.size(), sites_per_task, [&](std::size_t index) { partners[index] = partner(shape, made, halves, static_cast<std::uint32_t>(index)); });
    const auto leads = [&](std::size_t index) { return partners[index] == absent || partners[index] > index; };
    const auto leaders = std::views::indices(halves.size()) | std::views::filter(leads) | std::ranges::to<std::vector>();
    std::vector<std::uint32_t> numbers(halves.size());
    each(leaders.size(), sites_per_task, [&](std::size_t edge) { numbers[leaders[edge]] = static_cast<std::uint32_t>(edge); });
    each(halves.size(), sites_per_task, [&](std::size_t index) {
        const auto& half = halves[index];
        const auto other = partners[index];
        made.sides[half.triangle][half.corner] = numbers[leads(index) ? index : other];
        made.across[half.triangle][half.corner] = other == absent ? absent : 3U * halves[other].triangle + halves[other].corner;
    });

    constexpr std::uint32_t most_slivers = 16U;
    std::ranges::for_each(
        std::views::indices(static_cast<std::uint32_t>(count)) | std::views::filter([&](std::uint32_t triangle) { return longest[triangle] != absent; }), [&](std::uint32_t triangle) {
            const auto last = data::outcomes::iterate(Sliver{.triangle = triangle, .left = most_slivers}, [&](const Sliver& at) {
                const bool flat = at.left > 0U && longest[at.triangle] != absent;
                return flat ? made.beyond(at.triangle, longest[at.triangle]).transform([&](std::uint32_t corner) { return Sliver{.triangle = corner / 3U, .left = at.left - 1U}; }) : std::nullopt;
            });
            made.normals[triangle] = made.normals[last.triangle];
        });

    made.edges.resize(leaders.size());
    each(leaders.size(), sites_per_task, [&](std::size_t edge) {
        const auto& half = halves[leaders[edge]];
        const auto other = partners[leaders[edge]];
        made.edges[edge] = other == absent ? free_edge(shape, made, half) : shared_edge(shape, made, half, halves[other]);
    });
    return made;
}

auto fanned(const Shape& shape) -> Fans {
    Fans made{.starts = std::vector(shape.points.size() + 1UZ, 0U), .corners = std::vector<std::uint32_t>(3UZ * shape.triangles.size())};
    std::ranges::for_each(shape.triangles | std::views::join, [&](std::uint32_t point) { ++made.starts[point + 1U]; });
    std::partial_sum(made.starts.begin(), made.starts.end(), made.starts.begin());
    std::vector<std::uint32_t> filled(made.starts.begin(), std::ranges::prev(made.starts.end()));
    std::ranges::for_each(
        std::views::indices(static_cast<std::uint32_t>(made.corners.size())), [&](std::uint32_t corner) { made.corners[filled[shape.triangles[corner / 3U][corner % 3U]]++] = corner; });
    return made;
}

}
