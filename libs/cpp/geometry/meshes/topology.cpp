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

#include <Eigen/Core>

#include "data/outcomes/traversal.hxx"

#include "scene.hxx"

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
    float length{};
    std::uint32_t side{};
    Eigen::Vector3f weights;
};

struct Passage {
    std::optional<Entry> at;
    std::uint32_t left{};
};

struct Sliver {
    std::uint32_t triangle;
    std::uint32_t left;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CROSSINGS]

auto inward(const Shape& shape, std::uint32_t triangle, std::uint32_t side) -> Eigen::Vector3f {
    const Eigen::Vector3f along = shape.side(triangle, side).stableNormalized();
    const Eigen::Vector3f opposite = -shape.side(triangle, (side + 2U) % 3U);
    return (opposite - along * along.dot(opposite)).stableNormalized();
}

auto rates(const Shape& shape, std::uint32_t triangle, const Eigen::Vector3f& heading) -> Eigen::Vector3f {
    const auto rate = [&](std::uint32_t corner) {
        const Eigen::Vector3f within = inward(shape, triangle, (corner + 1U) % 3U);
        const float height = -within.dot(shape.side(triangle, corner));
        return height > 0.0F ? within.dot(heading) / height : 0.0F;
    };
    return {rate(0U), rate(1U), rate(2U)};
}

auto leaving(const Shape& shape, const Walk& at) -> Exit {
    const Eigen::Vector3f change = rates(shape, at.triangle, at.heading);
    const auto until = [&](std::uint32_t corner) { return change[corner] < 0.0F ? std::max(0.0F, at.weights[corner]) / -change[corner] : std::numeric_limits<float>::infinity(); };
    const Eigen::Vector3f times{until(0U), until(1U), until(2U)};
    int first{};
    const float limit = times.minCoeff(&first);
    const float length = std::min(limit, at.left);
    Eigen::Vector3f reached = (at.weights + length * change).cwiseMax(0.0F);
    reached[first] = limit <= at.left ? 0.0F : reached[first];
    return {.length = length, .side = limit <= at.left ? static_cast<std::uint32_t>((first + 1) % 3) : absent, .weights = reached / reached.sum()};
}

auto carried(const Shape& shape, std::uint32_t from, const Eigen::Vector3f& weights, std::uint32_t into) -> Eigen::Vector3f {
    const auto share = [&](std::size_t corner) {
        const auto point = shape.triangles[into][corner];
        return std::ranges::fold_left(
            std::views::indices(3UZ), 0.0F, [&](float held, std::size_t index) { return held + (shape.triangles[from][index] == point ? weights[static_cast<Eigen::Index>(index)] : 0.0F); });
    };
    return {share(0UZ), share(1UZ), share(2UZ)};
}

// --- [PAIRS]

auto together(std::span<const Half_edge> halves, std::uint32_t index) -> std::ranges::iota_view<std::uint32_t, std::uint32_t> {
    const auto same = [&](std::uint32_t other) { return halves[other].ends == halves[index].ends; };
    const auto before = std::ranges::distance(std::views::indices(index) | std::views::reverse | std::views::take_while(same));
    const auto after = std::ranges::distance(std::views::iota(index + 1U, static_cast<std::uint32_t>(halves.size())) | std::views::take_while(same));
    return std::views::iota(index - static_cast<std::uint32_t>(before), index + 1U + static_cast<std::uint32_t>(after));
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
    const auto nearest = [&] {
        return std::ranges::fold_left_first(meeting | std::views::transform(swept) | std::views::join, [](const Meeting& held, const Meeting& next) static {
            return next.swept < held.swept ? next : held;
        }).transform([](const Meeting& held) static { return held.half; });
    };
    return made.areas[halves[index].triangle] > 0.0F ? nearest() : std::nullopt;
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

// --- [DIHEDRALS]

auto edge_normal(const Shape& shape, const Topology& made, const Half_edge& half) -> Eigen::Vector3f {
    const auto between = [&] -> Eigen::Vector3f { return (shape.normals[3UZ * half.triangle + half.corner] + shape.normals[3UZ * half.triangle + (half.corner + 1U) % 3U]).stableNormalized(); };
    return shape.normals.empty() ? made.normals[half.triangle] : between();
}

auto dihedral(const Shape& shape, const Topology& made, const Half_edge& first, const Half_edge& second) -> Dihedral {
    const Eigen::Vector3f here = edge_normal(shape, made, first);
    const Eigen::Vector3f there = edge_normal(shape, made, second);
    const Eigen::Vector3f spread = inward(shape, second.triangle, second.corner) - inward(shape, first.triangle, first.corner);
    const float angle = std::atan2(here.cross(there).norm(), here.dot(there));
    return {.normal = (here + there).stableNormalized(), .turn = first.ends[0] != first.ends[1] ? std::copysign(angle, spread.dot(there - here)) : 0.0F};
}

}

// --- [EDGES]

auto connected(const Shape& shape, const Progress& progress) -> std::expected<Topology, mesh_status> {
    const auto count = shape.triangles.size();
    Topology made{
        .edges = {},
        .dihedrals = {},
        .sides = std::vector(count, std::array{absent, absent, absent}),
        .across = std::vector(count, std::array{absent, absent, absent}),
        .normals = std::vector<Eigen::Vector3f>(count),
        .areas = std::vector<float>(count)
    };
    std::vector<std::uint32_t> longest(count, absent);
    std::vector<Half_edge> halves(3UZ * count);
    std::vector<std::uint32_t> partners(halves.size());
    std::vector<std::uint32_t> leaders;
    const auto face_and_halve = [&](std::size_t index) {
        constexpr auto flat_share = 1.0e-5F;
        const auto triangle = static_cast<std::uint32_t>(index);
        const auto& corners = shape.triangles[index];
        const Eigen::Vector3f first = shape.points[corners[1]] - shape.points[corners[0]];
        const Eigen::Vector3f second = shape.points[corners[2]] - shape.points[corners[1]];
        const Eigen::Vector3f third = shape.points[corners[0]] - shape.points[corners[2]];
        const Eigen::Vector3f lengths_sq{first.squaredNorm(), second.squaredNorm(), third.squaredNorm()};
        const Eigen::Vector3f across = shape.outward * first.cross(-third);
        int longest_side{};
        const float size_sq = lengths_sq.maxCoeff(&longest_side);
        const float doubled = across.norm();
        const bool flat = !(doubled > flat_share * size_sq);
        made.normals[index] = flat ? Eigen::Vector3f::Zero() : Eigen::Vector3f{across / doubled};
        made.areas[index] = flat ? 0.0F : 0.5F * doubled;
        longest[index] = flat ? static_cast<std::uint32_t>(longest_side) : absent;
        std::ranges::for_each(std::views::indices(3U), [&](std::uint32_t corner) {
            const auto [low, high] = std::minmax({corners[corner], corners[(corner + 1U) % 3U]});
            halves[3UZ * index + corner] = {.ends = {low, high}, .triangle = triangle, .corner = corner};
        });
    };
    const auto pair = [&] {
        sort_range(halves);
        return each(halves.size(), items_per_task, progress.part(0.3), [&](std::size_t index) { partners[index] = partner(shape, made, halves, static_cast<std::uint32_t>(index)); });
    };
    const auto link_edge = [&](std::size_t edge) {
        const auto first = leaders[edge];
        const auto second = partners[first] == absent ? first : partners[first];
        const auto state = [&](const Half_edge& own, const Half_edge& other) {
            made.sides[own.triangle][own.corner] = static_cast<std::uint32_t>(edge);
            made.across[own.triangle][own.corner] = first == second ? absent : 3U * other.triangle + other.corner;
        };
        state(halves[first], halves[second]);
        state(halves[second], halves[first]);
    };
    const auto join_edge = [&](std::size_t edge) {
        const auto first = leaders[edge];
        const auto& half = halves[first];
        const auto other = partners[first];
        made.edges[edge] = {.ends = {half.ends[0], half.ends[1]}, .faces = {half.triangle, other == absent ? absent : halves[other].triangle}};
        made.dihedrals[edge] = other == absent ? Dihedral{.normal = edge_normal(shape, made, half), .turn = 0.0F} : dihedral(shape, made, half, halves[other]);
    };
    const auto assemble = [&] {
        leaders.reserve(halves.size() / 2UZ + 1UZ);
        leaders.append_range(
            std::views::indices(static_cast<std::uint32_t>(halves.size())) | std::views::filter([&](std::uint32_t half) { return partners[half] == absent || partners[half] > half; }));
        made.edges.resize(leaders.size());
        made.dihedrals.resize(leaders.size());
        const auto slivers = std::views::indices(count) | std::views::filter([&](std::size_t index) { return longest[index] != absent; }) | std::ranges::to<std::vector>();
        const auto lean = [&](std::size_t position) {
            constexpr std::uint32_t most_slivers = 16U;
            const auto index = slivers[position];
            const auto last = data::outcomes::iterate(Sliver{.triangle = static_cast<std::uint32_t>(index), .left = most_slivers}, [&](const Sliver& at) {
                const bool flat = at.left > 0U && longest[at.triangle] != absent;
                return flat ? made.beyond(at.triangle, longest[at.triangle]).transform([&](std::uint32_t corner) { return Sliver{.triangle = corner / 3U, .left = at.left - 1U}; }) : std::nullopt;
            });
            made.normals[index] = made.normals[last.triangle];
        };
        const auto two_pass = [&] {
            return each(leaders.size(), items_per_task, progress.part(0.1), link_edge).and_then([&] { return each_in_turn(slivers.size(), progress.part(0.1), lean); }).and_then([&] {
                return each(leaders.size(), items_per_task, progress.part(0.2), join_edge);
            });
        };
        const auto fused = [&] {
            return each(leaders.size(), items_per_task, progress.part(0.4), [&](std::size_t edge) {
                link_edge(edge);
                join_edge(edge);
            });
        };
        return slivers.empty() ? fused() : two_pass();
    };
    return each(count, items_per_task, progress.part(0.3), face_and_halve).and_then(pair).and_then(assemble).transform([&] { return std::move(made); });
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
    return data::outcomes::iterate(start, [&](const Walk& at) -> std::optional<Walk> {
        const auto exit = leaving(shape, at);
        const auto next = exit.side != absent && at.crossings > 0U ? entered(shape, {.triangle = at.triangle, .side = exit.side, .weights = exit.weights}) : std::nullopt;
        const auto crossed = [&](const Entry& entry) {
            const Eigen::Vector3f along = shape.side(at.triangle, exit.side).stableNormalized();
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
