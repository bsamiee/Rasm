#include "paths.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <iterator>
#include <limits>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/vectors.h"

namespace {

using data::outcomes::borrowed;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CURVES]

auto placed(packed_float3 held) -> simd_double3 { return simd_make_double3(double{held.x}, double{held.y}, double{held.z}); }

auto packed(simd_double3 held) -> packed_float3 { return {static_cast<float>(held.x), static_cast<float>(held.y), static_cast<float>(held.z)}; }

auto unit(simd_double3 way) -> simd_double3 {
    const auto length = simd_length(way);
    return length > 0.0 ? way / length : simd_double3{};
}

auto mixed(simd_double3 from, simd_double3 to, double share) -> simd_double3 { return from + share * (to - from); }

struct Quadratic {
    simd_double3 start;
    simd_double3 control;
    simd_double3 end;

    static auto approaching(simd_double3 start, simd_double3 leaving, simd_double3 arriving, simd_double3 end) -> Quadratic { return {start, 0.25 * (3.0 * (leaving + arriving) - start - end), end}; }

    auto length() const -> double {
        constexpr std::array gauss{std::pair{0.0, 0.5688888888888889}, std::pair{0.5384693101056831, 0.4786286704993665}, std::pair{0.9061798459386640, 0.2369268850561891}};
        const auto speed = [this](double at) { return simd_length(mixed(control - start, end - control, at)); };
        return std::ranges::fold_left(gauss, 0.0, [&](double sum, const auto& node) {
            const auto [reach, weight] = node;
            return sum + weight * (reach > 0.0 ? speed(0.5 - 0.5 * reach) + speed(0.5 + 0.5 * reach) : speed(0.5));
        });
    }
};

struct Turn {
    double along;
    double angle;

    auto packed() const -> packed_float2 { return {static_cast<float>(along), static_cast<float>(angle)}; }
};

struct Ends {
    simd_double3 arriving;
    simd_double3 leaving;
};

// --- [BOXES]

struct Box {
    std::array<float, 3> low{std::numeric_limits<float>::infinity(), std::numeric_limits<float>::infinity(), std::numeric_limits<float>::infinity()};
    std::array<float, 3> high{-std::numeric_limits<float>::infinity(), -std::numeric_limits<float>::infinity(), -std::numeric_limits<float>::infinity()};
    float width{};

    static auto of(const field_tree_leaf& leaf) -> Box {
        const auto at = [](const packed_float3& place) static { return Box{.low = {place.x, place.y, place.z}, .high = {place.x, place.y, place.z}}; };
        auto hull = at(leaf.start).joined(at(leaf.control)).joined(at(leaf.end));
        hull.width = std::max(leaf.widths.x, leaf.widths.y);
        return hull;
    }

    auto joined(const Box& other) const -> Box {
        return {
            .low = {std::min(low[0], other.low[0]), std::min(low[1], other.low[1]), std::min(low[2], other.low[2])},
            .high = {std::max(high[0], other.high[0]), std::max(high[1], other.high[1]), std::max(high[2], other.high[2])},
            .width = std::max(width, other.width)
        };
    }
};

struct Joined_node {
    field_tree_node node;
    Box box;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

#pragma clang unsafe_buffer_usage begin

template <typename Item, typename Held>
auto beyond(std::span<Held> held, std::size_t count) noexcept -> std::span<Item> {
    return {static_cast<Item*>(__builtin_assume_aligned(held.data() + held.size(), alignof(Item))), count};
}

#pragma clang unsafe_buffer_usage end

auto joined(std::span<const field_waypoint> rows, std::uint32_t row) -> bool { return rows[row].from < row; }

// --- [TREE]

auto level_sizes(std::uint32_t leaves) -> std::vector<std::uint32_t> {
    const auto levels = leaves > 0U ? std::max((static_cast<std::uint32_t>(std::bit_width(leaves - 1U)) + 1U) / 2U, 1U) : 0U;
    return std::views::indices(levels) | std::views::transform([leaves](std::uint32_t level) { return ((leaves - 1U) >> (2U * (level + 1U))) + 1U; }) | std::ranges::to<std::vector>();
}

auto tree_bytes(std::size_t leaves, std::size_t waypoints) -> std::size_t {
    const auto nodes = [&] { return std::ranges::fold_left(level_sizes(static_cast<std::uint32_t>(leaves)), 0UZ, std::plus{}); };
    return leaves > field_tree_leaf_limit
               ? 0UZ
               : sizeof(field_tree) + nodes() * sizeof(field_tree_node) + leaves * sizeof(field_tree_leaf) + waypoints * (sizeof(field_waypoint) + sizeof(field_path_extent));
}

auto spread(std::uint64_t cell) -> std::uint64_t {
    constexpr std::array steps{
        std::pair{32U, 0x1F00000000FFFFULL}, std::pair{16U, 0x1F0000FF0000FFULL}, std::pair{8U, 0x100F00F00F00F00FULL}, std::pair{4U, 0x10C30C30C30C30C3ULL}, std::pair{2U, 0x1249249249249249ULL}
    };
    return std::ranges::fold_left(steps, cell, [](std::uint64_t held, const auto& step) static { return (held | (held << step.first)) & step.second; });
}

auto along_curve(std::span<const Box> boxes) -> std::vector<std::uint32_t> {
    constexpr auto cells = 0x1p21F;
    const auto whole = std::ranges::fold_left(boxes, Box{}, [](const Box& held, const Box& box) static { return held.joined(box); });
    const auto code = [&](const Box& box) {
        return std::ranges::fold_left(std::views::indices(3UZ), std::uint64_t{}, [&](std::uint64_t held, std::size_t axis) {
            const auto extent = whole.high[axis] - whole.low[axis];
            const auto share = extent > 0.0F ? (0.5F * (box.low[axis] + box.high[axis]) - whole.low[axis]) / extent : 0.0F;
            return held | (spread(static_cast<std::uint64_t>(std::clamp(share * cells, 0.0F, cells - 1.0F))) << axis);
        });
    };
    auto codes =
        std::views::indices(static_cast<std::uint32_t>(boxes.size())) | std::views::transform([&](std::uint32_t at) { return std::pair{code(boxes[at]), at}; }) | std::ranges::to<std::vector>();
    std::ranges::sort(codes);
    return codes | std::views::values | std::ranges::to<std::vector>();
}

auto node_over(std::span<const Box> children, std::size_t node) -> Joined_node {
    const auto first = node * field_tree_children;
    const auto child = [&](std::size_t at) { return first + at < children.size() ? children[first + at] : Box{}; };
    const std::array<Box, field_tree_children> held{child(0UZ), child(1UZ), child(2UZ), child(3UZ)};
    const auto lanes = [&](auto value) { return packed_float4{value(held[0]), value(held[1]), value(held[2]), value(held[3])}; };
    const auto low = [&](std::size_t axis) { return lanes([axis](const Box& box) { return box.low[axis]; }); };
    const auto high = [&](std::size_t axis) { return lanes([axis](const Box& box) { return box.high[axis]; }); };
    return {
        .node = {.low = {low(0UZ), low(1UZ), low(2UZ)}, .high = {high(0UZ), high(1UZ), high(2UZ)}, .width = lanes([](const Box& box) static { return box.width; })},
        .box = std::ranges::fold_left(held, Box{}, [](const Box& whole, const Box& box) static { return whole.joined(box); })
    };
}

auto layout_of(std::uint32_t leaves, std::uint32_t waypoints, float seam) -> field_tree {
    const auto sizes = level_sizes(leaves);
    field_tree header{
        .leaf_count = leaves,
        .node_count = std::ranges::fold_left(sizes, std::uint32_t{}, std::plus{}),
        .level_count = static_cast<std::uint32_t>(sizes.size()),
        .waypoint_count = waypoints,
        .seam = seam,
        .first_node = {},
    };
    std::exclusive_scan(sizes.begin(), sizes.end(), std::begin(header.first_node), std::uint32_t{});
    return header;
}

auto write_tree(std::span<const field_tree_leaf> leaves, std::span<const field_waypoint> waypoints, std::span<const field_path_extent> extents, float seam, field_tree& tree) -> void {
    const auto sizes = level_sizes(static_cast<std::uint32_t>(leaves.size()));
    auto header = layout_of(static_cast<std::uint32_t>(leaves.size()), static_cast<std::uint32_t>(waypoints.size()), seam);
    tree = header;
    const auto nodes = beyond<field_tree_node>(std::span{&tree, 1UZ}, header.node_count);
    const auto ordered = beyond<field_tree_leaf>(nodes, leaves.size());
    const auto rows = beyond<field_waypoint>(ordered, waypoints.size());
    const auto hulls = leaves | std::views::transform(Box::of) | std::ranges::to<std::vector>();
    const auto pieces =
        std::views::indices(hulls.size() / 2UZ) | std::views::transform([&](std::size_t piece) { return hulls[2UZ * piece].joined(hulls[2UZ * piece + 1UZ]); }) | std::ranges::to<std::vector>();
    const auto order =
        along_curve(pieces) | std::views::transform([](std::uint32_t piece) static { return std::array{2U * piece, 2U * piece + 1U}; }) | std::views::join | std::ranges::to<std::vector>();
    std::ranges::transform(order, ordered.begin(), [&](std::uint32_t leaf) { return leaves[leaf]; });
    std::ranges::copy(waypoints, rows.begin());
    std::ranges::copy(extents, beyond<field_path_extent>(rows, extents.size()).begin());
    auto children = order | std::views::transform([&](std::uint32_t leaf) { return hulls[leaf]; }) | std::ranges::to<std::vector>();
    std::ranges::for_each(std::views::zip(sizes, std::span{header.first_node}), [&](const auto& level) {
        const auto [size, first] = level;
        const auto made = std::views::indices(std::size_t{size}) | std::views::transform([&](std::size_t node) { return node_over(children, node); }) | std::ranges::to<std::vector>();
        std::ranges::copy(made | std::views::transform(&Joined_node::node), nodes.subspan(first, size).begin());
        children = made | std::views::transform(&Joined_node::box) | std::ranges::to<std::vector>();
    });
}

// --- [PATHS]

struct Paths {
    std::span<const field_waypoint> rows;
    std::vector<std::uint32_t> roots;
    std::vector<std::uint32_t> contours;
    std::vector<std::uint32_t> before;
    std::vector<std::uint32_t> after;

    explicit Paths(std::span<const field_waypoint> waypoints [[clang::lifetimebound]])
        : rows{waypoints}, roots(waypoints.size()), contours(waypoints.size()), before(waypoints.size(), field_none), after(waypoints.size(), field_none) {
        std::uint32_t begun{};
        std::ranges::for_each(indices(), [&](std::uint32_t row) {
            const bool runs = joined(rows, row);
            roots[row] = runs ? roots[rows[row].from] : row;
            contours[row] = runs ? contours[rows[row].from] : begun++;
            before[row] = runs ? row : +field_none;
        });
        std::ranges::for_each(indices() | std::views::reverse | std::views::filter([this](std::uint32_t row) { return joined(rows, row); }), [&](std::uint32_t row) { after[rows[row].from] = row; });
        const auto closes = [&](std::uint32_t row) {
            const auto root = roots[row];
            return joined(rows, row) && after[row] == field_none && before[root] == field_none && after[root] != row && simd_distance(place(row), place(root)) == 0.0;
        };
        std::ranges::for_each(indices() | std::views::filter(closes), [&](std::uint32_t row) {
            before[roots[row]] = row;
            after[row] = after[roots[row]];
        });
    }

    auto indices() const -> decltype(std::views::indices(std::uint32_t{})) { return std::views::indices(static_cast<std::uint32_t>(rows.size())); }

    auto place(std::uint32_t row) const -> simd_double3 { return placed(rows[row].position); }

    auto chord(std::uint32_t row) const -> simd_double3 { return place(row) - place(rows[row].from); }

    auto ends(std::uint32_t joint, std::uint32_t onward) const -> Ends {
        const auto arriving = before[joint];
        const auto from = arriving != field_none ? chord(arriving) : simd_double3{};
        const auto to = onward != field_none ? chord(onward) : simd_double3{};
        const Ends straight{.arriving = unit(from), .leaving = unit(to)};
        const auto through = unit(simd_length(to) * straight.arriving + simd_length(from) * straight.leaving);
        const auto smooth = arriving != field_none && onward != field_none && onward == after[joint] ? static_cast<double>(rows[joint].smoothness) : 0.0;
        return {.arriving = mixed(straight.arriving, through, smooth), .leaving = mixed(straight.leaving, through, smooth)};
    }

    auto turn(std::uint32_t joint, std::uint32_t onward) const -> double {
        const auto [in, out] = ends(joint, onward);
        const auto across = simd_cross(in, out);
        const auto facing = unit(placed(rows[joint].facing));
        return before[joint] == field_none || onward == field_none ? 0.0 : std::atan2(simd_length_squared(facing) == 0.0 ? simd_length(across) : simd_dot(across, facing), simd_dot(in, out));
    }

    auto halves(std::uint32_t row) const -> std::array<Quadratic, 2> {
        const auto start = place(rows[row].from);
        const auto end = place(row);
        const auto third = simd_length(chord(row)) / 3.0;
        const auto leaving = start + third * ends(rows[row].from, row).leaving;
        const auto arriving = end - third * ends(row, after[row]).arriving;
        const auto first = mixed(start, leaving, 0.5);
        const auto last = mixed(arriving, end, 0.5);
        const auto between = mixed(leaving, arriving, 0.5);
        const auto middle = mixed(mixed(first, between, 0.5), mixed(between, last, 0.5), 0.5);
        return {Quadratic::approaching(start, first, mixed(first, between, 0.5), middle), Quadratic::approaching(middle, mixed(between, last, 0.5), last, end)};
    }
};

auto extents_of(const Paths& paths, std::span<const double> along, double corner) -> std::vector<field_path_extent> {
    constexpr auto away = std::numeric_limits<double>::infinity();
    std::vector<double> farthest(along.begin(), along.end());
    std::vector<Turn> behind(along.size(), Turn{.along = -away, .angle = 0.0});
    std::vector<Turn> ahead(along.size(), Turn{.along = away, .angle = 0.0});
    const auto runs = [&](std::uint32_t row) { return joined(paths.rows, row); };
    const auto met = [&](std::uint32_t joint, std::uint32_t onward, double at, const Turn& other) {
        const auto angle = paths.turn(joint, onward);
        return angle != 0.0 && std::abs(angle) >= corner ? Turn{.along = at, .angle = angle} : other;
    };
    std::ranges::for_each(paths.indices() | std::views::reverse | std::views::filter(runs), [&](std::uint32_t row) {
        auto& earlier = farthest[paths.rows[row].from];
        earlier = std::max(earlier, farthest[row]);
    });
    std::ranges::for_each(std::views::indices(2), [&](int) {
        std::ranges::for_each(paths.indices() | std::views::filter(runs), [&](std::uint32_t row) {
            const auto from = paths.rows[row].from;
            const auto arriving = paths.before[from];
            const auto wrapped = arriving == field_none ? Turn{.along = -away, .angle = 0.0}
                                 : arriving == from     ? behind[from]
                                                        : Turn{.along = behind[arriving].along - along[arriving], .angle = behind[arriving].angle};
            behind[row] = met(from, row, along[from], wrapped);
        });
        std::ranges::for_each(paths.indices() | std::views::reverse | std::views::filter(runs), [&](std::uint32_t row) {
            const auto next = paths.after[row];
            const auto wrapped = next == field_none ? Turn{.along = away, .angle = 0.0} : next > row ? ahead[next] : Turn{.along = ahead[next].along + along[row], .angle = ahead[next].angle};
            ahead[row] = met(row, next, along[row], wrapped);
        });
    });
    return paths.indices()
           | std::views::transform([&](std::uint32_t row) { return field_path_extent{.length = static_cast<float>(farthest[row]), .before = behind[row].packed(), .after = ahead[row].packed()}; })
           | std::ranges::to<std::vector>();
}

// --- [BRANCHES]

struct Bends {
    field_branch_bends held;
    std::uint32_t field;

    explicit Bends(const field_branch_bends& bends)
        : held{bends}, field{metal_seed_hashed(bends.seed)} {}

    auto halvings() const -> std::uint32_t { return std::min(held.depth, 12U); }

    auto draw(std::uint32_t row, std::uint32_t node, std::uint32_t use) const -> float {
        const auto root = mixed_word(mixed_word(mixed_word(field ^ row) ^ node) ^ use);
        const auto knot = std::floor(held.drift);
        const auto share = held.drift - knot;
        const auto drawn = [root](float place) { return std::ldexp(static_cast<float>(mixed_word(root ^ static_cast<std::uint32_t>(static_cast<std::int32_t>(place))) >> 8U), -23) - 1.0F; };
        return std::lerp(drawn(knot), drawn(knot + 1.0F), share * share * (3.0F - 2.0F * share));
    }

    auto sway(std::uint32_t row, std::uint32_t node, std::uint32_t side) const -> double {
        return std::ranges::fold_left(std::views::indices(halvings()), 0.0, [&](double sum, std::uint32_t halving) {
            const auto half = 1U << (halvings() - halving - 1U);
            const auto middle = node / (2U * half) * (2U * half) + half;
            const auto near = 1.0F - std::abs(static_cast<float>(node) - static_cast<float>(middle)) / static_cast<float>(half);
            return sum + double{near * held.displacement * std::pow(held.roughness, static_cast<float>(halving)) * draw(row, middle, side)};
        });
    }

    auto aside(simd_double3 way) const -> std::array<simd_double3, 2> {
        const auto along = unit(way);
        const auto facing = placed(held.facing);
        const auto free = simd_length_squared(facing) == 0.0;
        const auto least = std::abs(along.x) < 0.6 ? simd_make_double3(1.0, 0.0, 0.0) : simd_make_double3(0.0, 1.0, 0.0);
        const auto first = unit(simd_cross(free ? least : facing, along));
        return {first, free ? simd_cross(along, first) : simd_double3{}};
    }

    auto turned(simd_double3 heading, double turn, double around) const -> simd_double3 {
        const auto [first, second] = aside(heading);
        const auto side = simd_length_squared(second) > 0.0 ? std::cos(around) * first + std::sin(around) * second : first;
        return std::cos(turn) * unit(heading) + std::sin(turn) * side;
    }
};

auto standing_at(std::span<const field_branch_station> given, float time) -> std::vector<field_branch_station> {
    std::vector<field_branch_station> rows;
    std::vector<std::uint32_t> numbers(given.size());
    std::ranges::for_each(std::views::indices(given.size()), [&](std::size_t row) {
        const auto& to = given[row];
        const bool starts = to.parent == 0U;
        const auto& from = starts ? to : given[to.parent - 1U];
        const auto before = starts ? 0U : numbers[to.parent - 1U];
        const bool came = to.arrival <= time;
        const auto share = came ? 1.0F : (time - from.arrival) / (to.arrival - from.arrival);
        const field_branch_station station{
            .position = came ? to.position : packed(mixed(placed(from.position), placed(to.position), double{share})),
            .radius = std::lerp(from.radius, to.radius, share),
            .distance = std::lerp(from.distance, to.distance, share),
            .arrival = std::min(to.arrival, time),
            .parent = before,
            .order = to.order
        };
        const bool stands = starts ? came : before > 0U && (came || from.arrival < time);
        rows.append_range(std::views::repeat(station, stands ? 1 : 0));
        numbers[row] = stands ? static_cast<std::uint32_t>(rows.size()) : 0U;
    });
    return rows;
}

auto thicken(std::span<field_branch_station> rows, const field_branch_girth& girth) -> void {
    const auto power = double{girth.power};
    std::vector<double> joined(rows.size());
    std::ranges::for_each(std::views::indices(rows.size()) | std::views::reverse, [&](std::size_t row) {
        auto& station = rows[row];
        const auto from = station.parent > 0U ? station.parent - 1UZ : row;
        station.radius = joined[row] > 0.0 ? std::min(static_cast<float>(std::pow(joined[row], 1.0 / power)), girth.widest) : girth.tip;
        joined[from] += std::pow(double{station.radius} + (double{girth.thickening} * (double{station.distance} - double{rows[from].distance})), power);
    });
}

auto joined_count(std::span<const field_waypoint> rows) -> std::size_t {
    return static_cast<std::size_t>(std::ranges::count_if(std::views::indices(static_cast<std::uint32_t>(rows.size())), [rows](std::uint32_t row) { return joined(rows, row); }));
}

}

float field_branch_draw(const field_branch_bends* _Nonnull const bends, const uint32_t row, const uint32_t node, const uint32_t use) noexcept { return Bends{*bends}.draw(row, node, use); }

packed_float3 field_branch_turned(const field_branch_bends* _Nonnull const bends, const packed_float3 heading, const float turn, const float around) noexcept {
    return packed(Bends{*bends}.turned(placed(heading), double{turn}, double{around}));
}

size_t field_branches_bend(const field_branch_station* _Nullable const stations,
    const size_t count,
    const field_branch_bends* _Nonnull const bends,
    field_branch_station* _Nullable const bent,
    const size_t capacity) noexcept {
    const auto given = borrowed(stations, count);
    const Bends shape{*bends};
    const auto pieces = [&](const field_branch_station& station) { return station.parent > 0U ? 1UZ << shape.halvings() : 1UZ; };
    std::vector<std::size_t> last(given.size());
    std::transform_inclusive_scan(given.begin(), given.end(), last.begin(), std::plus{}, pieces, 0UZ);
    const auto total = last.empty() ? 0UZ : last.back();
    const auto rows = borrowed(bent, total <= capacity ? total : 0UZ);
    std::ranges::for_each(std::views::indices(rows.empty() ? 0UZ : given.size()), [&](std::size_t row) {
        const auto& to = given[row];
        const auto parts = pieces(to);
        const auto first = last[row] - parts;
        const auto before = to.parent > 0U ? last[to.parent - 1U] : 0UZ;
        const auto from = to.parent > 0U ? rows[before - 1U] : to;
        const auto way = placed(to.position) - placed(from.position);
        const auto [left, up] = shape.aside(way);
        const auto number = static_cast<std::uint32_t>(row);
        std::ranges::for_each(std::views::indices(parts), [&](std::size_t piece) {
            const auto node = static_cast<std::uint32_t>(piece + 1UZ);
            const auto share = static_cast<float>(node) / static_cast<float>(parts);
            const auto strayed = simd_length(way) * (shape.sway(number, node, 0U) * left + shape.sway(number, node, 1U) * up);
            const auto position = node == parts ? to.position : packed(placed(from.position) + double{share} * way + strayed);
            const auto& behind = piece == 0UZ ? from : rows[first + piece - 1UZ];
            rows[first + piece] = {
                .position = position,
                .radius = std::lerp(from.radius, to.radius, share),
                .distance = to.parent > 0U ? behind.distance + static_cast<float>(simd_distance(placed(position), placed(behind.position))) : to.distance,
                .arrival = std::lerp(from.arrival, to.arrival, share),
                .parent = static_cast<std::uint32_t>(piece > 0UZ ? first + piece : before),
                .order = to.order
            };
        });
    });
    return total;
}

size_t field_branches_trim(const field_branch_station* _Nullable const stations,
    const size_t count,
    const float time,
    const field_branch_girth* _Nullable const girth,
    field_branch_station* _Nullable const trimmed,
    const size_t capacity) noexcept {
    auto rows = standing_at(borrowed(stations, count), time);
    std::ranges::for_each(borrowed(girth, 1UZ), [&](const field_branch_girth& asked) { thicken(rows, asked); });
    const auto room = borrowed(trimmed, rows.size() <= capacity ? rows.size() : 0UZ);
    std::ranges::copy(std::span{rows}.first(room.size()), room.begin());
    return rows.size();
}

size_t field_tree_size(const field_waypoint* _Nullable const waypoints, const uint32_t count) noexcept { return tree_bytes(2UZ * joined_count(borrowed(waypoints, count)), count); }

void field_tree_write(const field_waypoint* _Nullable const waypoints, const uint32_t count, const float corner, field_tree* _Nonnull const tree) noexcept {
    constexpr auto rounding = 0x1p-20F;
    const Paths paths{borrowed(waypoints, count)};
    std::vector<double> along(paths.rows.size());
    std::vector<field_tree_leaf> leaves;
    leaves.reserve(2UZ * joined_count(paths.rows));
    std::ranges::for_each(paths.indices() | std::views::filter([&](std::uint32_t row) { return joined(paths.rows, row); }), [&](std::uint32_t row) {
        const auto& to = paths.rows[row];
        const auto& from = paths.rows[to.from];
        const auto halves = paths.halves(row);
        const auto first = halves[0].length();
        const auto whole = first + halves[1].length();
        const auto share = whole > 0.0 ? static_cast<float>(first / whole) : 0.5F;
        const auto start = along[to.from];
        const auto leaf = [&](const Quadratic& piece, packed_float2 shares, double entered, double left) {
            const auto width = [&](float at) { return std::lerp(from.width, to.width, at); };
            return field_tree_leaf{
                .start = packed(piece.start),
                .start_along = static_cast<float>(entered),
                .control = packed(piece.control),
                .end_along = static_cast<float>(left),
                .end = packed(piece.end),
                .source = row,
                .widths = {width(shares.x), width(shares.y)},
                .shares = shares,
                .contour = paths.contours[row],
            };
        };
        along[row] = start + whole;
        leaves.push_back(leaf(halves[0], packed_float2{0.0F, share}, start, start + first));
        leaves.push_back(leaf(halves[1], packed_float2{share, 1.0F}, start + first, start + whole));
    });
    const auto farthest = std::ranges::fold_left(
        paths.rows, 0.0F, [](float most, const field_waypoint& row) static { return std::max({most, std::abs(row.position.x), std::abs(row.position.y), std::abs(row.position.z)}); });
    write_tree(leaves, paths.rows, extents_of(paths, along, static_cast<double>(corner)), rounding * farthest, *tree);
}

size_t field_outline_tree_size(const uint32_t leaf_count) noexcept { return tree_bytes(leaf_count, 0UZ); }

field_tree field_outline_tree_layout(const uint32_t leaf_count, const float seam) noexcept { return layout_of(leaf_count, 0U, seam); }

void field_outline_tree_write(const field_tree_leaf* _Nullable const leaves, const uint32_t leaf_count, const float seam, field_tree* _Nonnull const tree) noexcept {
    write_tree(borrowed(leaves, leaf_count), {}, {}, seam, *tree);
}
