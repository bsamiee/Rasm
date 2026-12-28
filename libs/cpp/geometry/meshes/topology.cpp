#include "topology.hpp"

#include <oneapi/tbb/parallel_sort.h>

#include <Eigen/Core>
#include <Eigen/Geometry>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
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

struct Exit {
    float length;
    std::uint32_t side;
    Eigen::Vector3f weights;
};

struct Passage {
    std::optional<Entry> at;
    std::uint32_t left;
};

struct Sliver {
    std::uint32_t triangle;
    std::uint32_t left;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto halves_of(const Shape& shape, const Progress& progress) -> std::expected<std::vector<Half_edge>, mesh_status> {
    std::vector<Half_edge> halves(3UZ * shape.triangles.size());
    const auto state = [&](std::size_t index) {
        const auto corner = index % 3UZ;
        const auto& corners = shape.triangles[index / 3UZ];
        const auto [low, high] = std::minmax({corners[corner], corners[(corner + 1UZ) % 3UZ]});
        halves[index] = {.ends = {low, high}, .triangle = static_cast<std::uint32_t>(index / 3UZ), .corner = static_cast<std::uint32_t>(corner)};
    };
    return each(halves.size(), sites_per_task, progress, state).transform([&] {
        oneapi::tbb::parallel_sort(halves);
        return std::move(halves);
    });
}

// --- [CROSSINGS]

auto inward(const Shape& shape, std::uint32_t triangle, std::uint32_t side) -> Eigen::Vector3f {
    const Eigen::Matrix3f corners = shape.corners(triangle);
    const Eigen::Vector3f along = (corners.col((side + 1U) % 3U) - corners.col(side)).stableNormalized();
    const Eigen::Vector3f opposite = corners.col((side + 2U) % 3U) - corners.col(side);
    return (opposite - along * along.dot(opposite)).stableNormalized();
}

auto rates(const Shape& shape, std::uint32_t triangle, const Eigen::Vector3f& heading) -> Eigen::Vector3f {
    const Eigen::Matrix3f corners = shape.corners(triangle);
    const auto rate = [&](std::uint32_t corner) {
        const auto side = (corner + 1U) % 3U;
        const Eigen::Vector3f within = inward(shape, triangle, side);
        const float height = within.dot(corners.col(corner) - corners.col(side));
        return height > 0.0F ? within.dot(heading) / height : 0.0F;
    };
    return {rate(0U), rate(1U), rate(2U)};
}

auto leaving(const Shape& shape, std::uint32_t triangle, const Eigen::Vector3f& weights, const Eigen::Vector3f& heading, float most) -> Exit {
    const Eigen::Vector3f change = rates(shape, triangle, heading);
    const auto until = [&](std::uint32_t corner) { return change[corner] < 0.0F ? std::max(0.0F, weights[corner]) / -change[corner] : std::numeric_limits<float>::infinity(); };
    const auto first = std::ranges::min(std::views::indices(3U), {}, until);
    const float length = std::min(until(first), most);
    Eigen::Vector3f reached = (weights + length * change).cwiseMax(0.0F);
    reached[first] = until(first) <= most ? 0.0F : reached[first];
    return {.length = length, .side = until(first) <= most ? (first + 1U) % 3U : absent, .weights = reached / reached.sum()};
}

auto carried(const Shape& shape, std::uint32_t from, const Eigen::Vector3f& weights, std::uint32_t to) -> Eigen::Vector3f {
    const auto share = [&](std::size_t corner) {
        const auto point = shape.triangles[to][corner];
        return std::ranges::fold_left(
            std::views::indices(3UZ), 0.0F, [&](float held, std::size_t index) { return held + (shape.triangles[from][index] == point ? weights[static_cast<Eigen::Index>(index)] : 0.0F); });
    };
    return {share(0UZ), share(1UZ), share(2UZ)};
}

// --- [PAIRS]

auto together(std::span<const Half_edge> halves, std::uint32_t index) -> std::ranges::iota_view<std::uint32_t, std::uint32_t> {
    const auto same = [&](std::uint32_t other) { return halves[other].ends == halves[index].ends; };
    const auto before = std::ranges::distance(std::views::indices(index) | std::views::reverse | std::views::take_while(same));
    const auto after = std::ranges::distance(std::views::iota(index, static_cast<std::uint32_t>(halves.size())) | std::views::take_while(same));
    return std::views::iota(index - static_cast<std::uint32_t>(before), index + static_cast<std::uint32_t>(after));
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
    const Eigen::Vector3f spread = inward(shape, second.triangle, second.corner) - inward(shape, first.triangle, first.corner);
    const float angle = std::atan2(here.cross(there).norm(), here.dot(there));
    return {
        .ends = first.ends,
        .faces = {first.triangle, second.triangle},
        .normal = (here + there).stableNormalized(),
        .turn = first.ends[0] != first.ends[1] ? std::copysign(angle, spread.dot(there - here)) : 0.0F
    };
}

}

auto connected(const Shape& shape, const Progress& progress) -> std::expected<Topology, mesh_status> {
    const auto count = shape.triangles.size();
    Topology made{
        .edges = {},
        .sides = std::vector(count, std::array{absent, absent, absent}),
        .across = std::vector(count, std::array{absent, absent, absent}),
        .normals = std::vector<Eigen::Vector3f>(count),
        .areas = std::vector<float>(count)
    };
    std::vector<std::uint32_t> longest(count, absent);
    std::vector<Half_edge> halves;
    std::vector<std::uint32_t> partners(3UZ * count);
    std::vector<std::size_t> leaders;
    const auto leads = [&](std::size_t index) { return partners[index] == absent || partners[index] > index; };
    const auto face = [&](std::size_t triangle) {
        constexpr auto flat_share = 1.0e-5F;
        const Eigen::Matrix3f places = shape.corners(static_cast<std::uint32_t>(triangle));
        const Eigen::Vector3f lengths{(places.col(1) - places.col(0)).norm(), (places.col(2) - places.col(1)).norm(), (places.col(0) - places.col(2)).norm()};
        const Eigen::Vector3f across = shape.face(static_cast<std::uint32_t>(triangle));
        const float size = lengths.maxCoeff();
        const float doubled = across.norm();
        const bool flat = !(doubled > flat_share * size * size);
        made.normals[triangle] = flat ? Eigen::Vector3f::Zero() : Eigen::Vector3f{across / doubled};
        made.areas[triangle] = flat ? 0.0F : 0.5F * doubled;
        longest[triangle] = flat ? static_cast<std::uint32_t>(std::distance(lengths.begin(), std::ranges::max_element(lengths))) : absent;
    };
    const auto pair = [&](std::vector<Half_edge> sorted) {
        halves = std::move(sorted);
        return each(halves.size(), sites_per_task, progress.part(0.3), [&](std::size_t index) { partners[index] = partner(shape, made, halves, static_cast<std::uint32_t>(index)); });
    };
    const auto number = [&] {
        leaders = std::views::indices(halves.size()) | std::views::filter(leads) | std::ranges::to<std::vector>();
        std::vector<std::uint32_t> numbers(halves.size());
        each(leaders.size(), sites_per_task, [&](std::size_t edge) { numbers[leaders[edge]] = static_cast<std::uint32_t>(edge); });
        return each(halves.size(), sites_per_task, progress.part(0.1), [&](std::size_t index) {
            const auto& half = halves[index];
            const auto other = partners[index];
            made.sides[half.triangle][half.corner] = numbers[leads(index) ? index : other];
            made.across[half.triangle][half.corner] = other == absent ? absent : 3U * halves[other].triangle + halves[other].corner;
        });
    };
    const auto lean = [&](std::size_t index) {
        constexpr std::uint32_t most_slivers = 16U;
        const Sliver first{.triangle = static_cast<std::uint32_t>(index), .left = longest[index] != absent ? most_slivers : 0U};
        const auto last = data::outcomes::iterate(first, [&](const Sliver& at) {
            const bool flat = at.left > 0U && longest[at.triangle] != absent;
            return flat ? made.beyond(at.triangle, longest[at.triangle]).transform([&](std::uint32_t corner) { return Sliver{.triangle = corner / 3U, .left = at.left - 1U}; }) : std::nullopt;
        });
        made.normals[index] = made.normals[last.triangle];
    };
    const auto join = [&] {
        made.edges.resize(leaders.size());
        return each(leaders.size(), sites_per_task, progress.part(0.2), [&](std::size_t edge) {
            const auto& half = halves[leaders[edge]];
            const auto other = partners[leaders[edge]];
            made.edges[edge] = other == absent ? free_edge(shape, made, half) : shared_edge(shape, made, half, halves[other]);
        });
    };
    return each(count, sites_per_task, progress.part(0.1), face)
        .and_then([&] { return halves_of(shape, progress.part(0.2)); })
        .and_then(pair)
        .and_then(number)
        .and_then([&] { return each_in_turn(count, progress.part(0.1), lean); })
        .and_then(join)
        .transform([&] { return std::move(made); });
}

auto entered(const Shape& shape, const Entry& from) -> std::optional<Entry> {
    constexpr std::uint32_t most_flat = 32U;
    const auto& edges = shape.edges();
    const auto over = [&](const Entry& at) {
        return edges.beyond(at.triangle, at.side).transform([&](std::uint32_t corner) {
            return Entry{.triangle = corner / 3U, .side = corner % 3U, .weights = carried(shape, at.triangle, at.weights, corner / 3U)};
        });
    };
    const auto through = [&](const Entry& at) {
        const Eigen::Matrix3f corners = shape.corners(at.triangle);
        const Eigen::Vector3f place = corners * at.weights;
        const auto onto = [&](std::uint32_t side) { return Entry{.triangle = at.triangle, .side = side, .weights = nearest_on_side<3>(corners, side, place)}; };
        return std::ranges::min(onto((at.side + 1U) % 3U), onto((at.side + 2U) % 3U), {}, [&](const Entry& held) { return (corners * held.weights - place).squaredNorm(); });
    };
    return data::outcomes::iterate(Passage{.at = over(from), .left = most_flat}, [&](const Passage& held) -> std::optional<Passage> {
        const bool flat = held.at && held.left > 0U && edges.areas[held.at->triangle] <= 0.0F;
        return flat ? std::optional{Passage{.at = over(through(*held.at)), .left = held.left - 1U}} : std::nullopt;
    }).at;
}

auto walked(const Shape& shape, const Walk& start) -> Walk {
    const auto& edges = shape.edges();
    return data::outcomes::iterate(start, [&](const Walk& at) -> std::optional<Walk> {
        const auto exit = leaving(shape, at.triangle, at.weights, at.heading, at.left);
        const auto next = exit.side != absent && at.crossings > 0U ? entered(shape, {.triangle = at.triangle, .side = exit.side, .weights = exit.weights}) : std::nullopt;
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
